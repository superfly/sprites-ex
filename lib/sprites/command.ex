defmodule Sprites.Command do
  @moduledoc """
  Represents a running command on a sprite.

  Uses a GenServer to manage the WebSocket connection via gun.
  Messages are sent to the owner process:

    * `{:stdout, command, data}` - stdout data received
    * `{:stderr, command, data}` - stderr data received
    * `{:exit, command, exit_code}` - command completed
    * `{:error, command, reason}` - error occurred
    * `{:session_info, %{ref: ref}, session_id}` - provider session identity
      (only when `session_info: true`; normalized to a string)

  Supports two execution modes:

    * **Direct mode** (default) — opens a new WebSocket per command to `/exec`
    * **Control mode** — multiplexes over a persistent WebSocket to `/control`

  Both modes accept the same exec options (see `Sprites.spawn/4`), including
  `:max_run_after_disconnect`, a duration string such as `"10s"` that limits how
  long the command keeps running after the client disconnects.
  """

  use GenServer

  alias Sprites.{Sprite, Protocol, Error, Control, ControlConn, ClientSignals}

  defstruct [:ref, :pid, :sprite, :owner, :tty_mode]

  @type t :: %__MODULE__{
          ref: reference(),
          pid: pid(),
          sprite: Sprite.t(),
          owner: pid(),
          tty_mode: boolean()
        }

  # Client API

  @doc """
  Starts a command asynchronously.

  Raises `ArgumentError` if `:max_run_after_disconnect` is not a duration string.
  """
  @spec start(Sprite.t(), String.t(), [String.t()], keyword()) :: {:ok, t()} | {:error, term()}
  def start(sprite, command, args, opts \\ []) do
    # Validate up front so bad options raise in the caller instead of crashing
    # the command process (which in control mode would leak a checked-out
    # connection).
    _ = Sprite.max_run_after_disconnect(opts)

    owner = Keyword.get(opts, :owner, self())
    tty_mode = Keyword.get(opts, :tty, false)

    ref = make_ref()

    init_args = %{
      sprite: sprite,
      command: command,
      args: args,
      opts: opts,
      owner: owner,
      ref: ref
    }

    case GenServer.start(__MODULE__, init_args) do
      {:ok, pid} ->
        {:ok,
         %__MODULE__{
           ref: ref,
           pid: pid,
           sprite: sprite,
           owner: owner,
           tty_mode: tty_mode
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Runs a command synchronously (blocking).
  Returns `{output, exit_code}`.
  """
  @spec run(Sprite.t(), String.t(), [String.t()], keyword()) :: {binary(), non_neg_integer()}
  def run(sprite, command, args, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, :infinity)
    stderr_to_stdout = Keyword.get(opts, :stderr_to_stdout, false)

    case start(sprite, command, args, opts) do
      {:ok, cmd} ->
        collect_output(cmd, "", stderr_to_stdout, timeout)

      {:error, reason} ->
        raise "Failed to start command: #{inspect(reason)}"
    end
  end

  # Wait to send the next stdin message while gun has more than this many
  # messages queued, so a large write doesn't queue unbounded memory.
  @stdin_max_queued 1
  @stdin_drain_poll_ms 2

  @doc """
  Writes to stdin.

  Data is sent as one WebSocket message per `Sprites.Protocol.stdin_chunk_size/0`
  bytes, and each message waits until at most one earlier message is still
  queued on the connection. Returns `{:error, :not_connected}` if the command
  ends partway through a write; the rest is dropped. Writes over one chunk
  from several processes at once may interleave.
  """
  @spec write_stdin(t(), iodata()) :: :ok | {:error, term()}
  def write_stdin(%__MODULE__{pid: pid}, data) do
    data
    |> IO.iodata_to_binary()
    |> Protocol.stdin_chunks()
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {chunk, index}, :ok ->
      case write_stdin_chunk(pid, chunk, index) do
        {:ok, transport} ->
          wait_for_drain(transport)
          {:cont, :ok}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  # Sends one stdin message. A command that ends after the first message of a
  # write has been sent drops the rest instead of crashing the caller.
  defp write_stdin_chunk(pid, chunk, 0), do: GenServer.call(pid, {:write_stdin, chunk})

  defp write_stdin_chunk(pid, chunk, _index) do
    GenServer.call(pid, {:write_stdin, chunk})
  catch
    :exit, _ -> {:error, :not_connected}
  end

  # Blocks while the gun connection has more than @stdin_max_queued messages
  # queued; returns once it has caught up or exited. A connection on another
  # node can't be inspected, so writes to it don't wait.
  defp wait_for_drain(transport) when node(transport) != node(), do: :ok

  defp wait_for_drain(transport) do
    case Process.info(transport, :message_queue_len) do
      {:message_queue_len, queued} when queued > @stdin_max_queued ->
        Process.sleep(@stdin_drain_poll_ms)
        wait_for_drain(transport)

      _ ->
        :ok
    end
  end

  @doc """
  Closes stdin (sends EOF).
  """
  @spec close_stdin(t()) :: :ok
  def close_stdin(%__MODULE__{pid: pid}) do
    GenServer.cast(pid, :close_stdin)
  end

  @doc """
  Waits for command completion.
  """
  @spec await(t(), timeout()) :: {:ok, non_neg_integer()} | {:error, term()}
  def await(%__MODULE__{ref: ref}, timeout \\ :infinity) do
    receive do
      {:exit, %{ref: ^ref}, exit_code} -> {:ok, exit_code}
      {:error, %{ref: ^ref}, reason} -> {:error, reason}
    after
      timeout -> {:error, :timeout}
    end
  end

  @doc """
  Resizes the TTY.
  """
  @spec resize(t(), pos_integer(), pos_integer()) :: :ok
  def resize(%__MODULE__{pid: pid}, rows, cols) do
    GenServer.cast(pid, {:resize, rows, cols})
  end

  # GenServer callbacks

  @impl true
  def init(%{sprite: sprite, command: command, args: args, opts: opts, owner: owner, ref: ref}) do
    tty_mode = Keyword.get(opts, :tty, false)
    token = Sprite.token(sprite)
    stdin = Keyword.get(opts, :stdin, false)

    base_state = %{
      owner: owner,
      ref: ref,
      tty_mode: tty_mode,
      report_session_info: Keyword.get(opts, :session_info, false) == true,
      session_id: nil,
      conn: nil,
      stream_ref: nil,
      exit_code: nil,
      token: token,
      sprite: sprite,
      using_control: false,
      control_conn: nil
    }

    if Sprite.control_mode?(sprite) and Control.control_supported?(sprite) do
      case try_control_connect(sprite, command, args, opts, stdin, base_state) do
        {:ok, state} ->
          {:ok, state}

        {:fallback, _reason} ->
          do_direct_init(sprite, command, args, opts, token, base_state)
      end
    else
      do_direct_init(sprite, command, args, opts, token, base_state)
    end
  end

  defp try_control_connect(sprite, command, args, opts, stdin, state) do
    case Control.checkout(sprite) do
      {:ok, conn_pid} ->
        op_args = build_control_args(command, args, opts, stdin)

        case ControlConn.start_op(conn_pid, self(), "exec", op_args) do
          :ok ->
            {:ok, %{state | using_control: true, control_conn: conn_pid}}

          {:error, reason} ->
            Control.checkin(sprite, conn_pid)
            {:fallback, reason}
        end

      {:error, {:control_not_supported, _}} ->
        Control.mark_unsupported(sprite)
        {:fallback, :control_not_supported}

      {:error, reason} ->
        {:fallback, reason}
    end
  end

  defp build_control_args(command, args, opts, stdin) do
    %{"cmd" => [command | args]}
    |> put_control_dir(opts)
    |> put_control_env(opts)
    |> put_control_tty(opts)
    |> put_control_max_run_after_disconnect(opts)
    |> Map.put("stdin", if(stdin, do: "true", else: "false"))
  end

  defp put_control_dir(control_args, opts) do
    case Keyword.get(opts, :dir) do
      nil -> control_args
      dir -> Map.put(control_args, "dir", dir)
    end
  end

  defp put_control_env(control_args, opts) do
    case Keyword.get(opts, :env, []) do
      [] -> control_args
      env_list -> Map.put(control_args, "env", Enum.map(env_list, fn {k, v} -> "#{k}=#{v}" end))
    end
  end

  defp put_control_tty(control_args, opts) do
    if Keyword.get(opts, :tty, false) do
      rows = Keyword.get(opts, :tty_rows, 24)
      cols = Keyword.get(opts, :tty_cols, 80)

      control_args
      |> Map.put("tty", "true")
      |> Map.put("rows", to_string(rows))
      |> Map.put("cols", to_string(cols))
    else
      control_args
    end
  end

  defp put_control_max_run_after_disconnect(control_args, opts) do
    case Sprite.max_run_after_disconnect(opts) do
      nil -> control_args
      duration -> Map.put(control_args, "max_run_after_disconnect", duration)
    end
  end

  defp do_direct_init(sprite, command, args, opts, token, state) do
    url = Sprite.exec_url(sprite, command, args, opts)
    state = Map.put(state, :url, url)

    case do_connect(url, token) do
      {:ok, conn, stream_ref} ->
        {:ok, %{state | conn: conn, stream_ref: stream_ref}}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp do_connect(url, token) do
    uri = URI.parse(url)
    host = String.to_charlist(uri.host)
    port = uri.port || if(uri.scheme == "wss", do: 443, else: 80)

    gun_opts = Sprites.Transport.gun_opts(uri.scheme)

    case :gun.open(host, port, gun_opts) do
      {:ok, conn} ->
        case :gun.await_up(conn, 10_000) do
          {:ok, _protocol} ->
            path = "#{uri.path}?#{uri.query || ""}"
            headers = ClientSignals.auth_headers(token)
            stream_ref = :gun.ws_upgrade(conn, path, headers)

            # Wait for WebSocket upgrade
            receive do
              {:gun_upgrade, ^conn, ^stream_ref, ["websocket"], _headers} ->
                {:ok, conn, stream_ref}

              {:gun_response, ^conn, ^stream_ref, is_fin, status, headers} ->
                # Try to read the response body and parse as structured API error
                body = read_response_body(conn, stream_ref, is_fin)
                :gun.close(conn)

                case Error.parse_api_error(status, body, headers) do
                  {:ok, %Error.APIError{} = api_error} ->
                    {:error, api_error}

                  {:ok, nil} ->
                    {:error, {:upgrade_failed, status}}
                end

              {:gun_error, ^conn, ^stream_ref, reason} ->
                :gun.close(conn)
                {:error, reason}

              {:gun_error, ^conn, reason} ->
                :gun.close(conn)
                {:error, reason}
            after
              10_000 ->
                :gun.close(conn)
                {:error, :upgrade_timeout}
            end

          {:error, reason} ->
            :gun.close(conn)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # --- Control mode handle_info clauses ---

  @impl true
  def handle_info(
        {:control_data, :binary, data},
        %{using_control: true} = state
      ) do
    handle_binary_frame(data, state)
  end

  def handle_info(
        {:control_data, :text, text},
        %{using_control: true} = state
      ) do
    handle_text_frame(text, state)
  end

  def handle_info({:control_op_complete, code}, %{using_control: true} = state)
      when not (is_integer(code) and code in 0..255) do
    protocol_error(state, :invalid_exit_code)
  end

  def handle_info(
        {:control_op_complete, exit_code},
        %{using_control: true, owner: owner, ref: ref, sprite: sprite, control_conn: conn_pid} =
          state
      ) do
    # In control mode, op.complete is the authoritative signal.
    # If we haven't already sent an exit message (from exit stream), send now.
    if state.exit_code == nil do
      send(owner, {:exit, %{ref: ref}, exit_code})
    end

    Control.checkin(sprite, conn_pid)
    {:stop, :normal, %{state | exit_code: exit_code, control_conn: nil}}
  end

  def handle_info(
        {:control_op_error, reason},
        %{using_control: true, owner: owner, ref: ref, sprite: sprite, control_conn: conn_pid} =
          state
      ) do
    send(owner, {:error, %{ref: ref}, reason})
    Control.checkin(sprite, conn_pid)
    {:stop, :normal, %{state | control_conn: nil}}
  end

  # --- Direct mode handle_info clauses ---

  def handle_info({:gun_ws, conn, _stream_ref, {:binary, data}}, %{conn: conn} = state) do
    handle_binary_frame(data, state)
  end

  def handle_info({:gun_ws, conn, _stream_ref, {:text, json}}, %{conn: conn} = state) do
    handle_text_frame(json, state)
  end

  def handle_info({:gun_ws, conn, _stream_ref, {:close, code, reason}}, %{conn: conn} = state) do
    handle_close_frame(code, reason, state)
  end

  def handle_info({:gun_down, conn, _protocol, reason, _killed_streams}, %{conn: conn} = state) do
    if state.exit_code == nil do
      # For normal closes (:closed, :normal), drain any pending WS frames
      # from the mailbox before reporting an error. The exit frame may have
      # been delivered but not yet processed.
      state = drain_pending_frames(state)

      if state.exit_code == nil and is_nil(Map.get(state, :terminal_error)) do
        # Still no exit code after draining — report as error
        send(state.owner, {:error, %{ref: state.ref}, reason})
      end
    end

    {:stop, :normal, state}
  end

  def handle_info({:gun_error, conn, _stream_ref, reason}, %{conn: conn} = state) do
    send(state.owner, {:error, %{ref: state.ref}, reason})
    {:stop, :normal, state}
  end

  def handle_info({:gun_error, conn, reason}, %{conn: conn} = state) do
    send(state.owner, {:error, %{ref: state.ref}, reason})
    {:stop, :normal, state}
  end

  def handle_info(_message, state) do
    {:noreply, state}
  end

  # --- Write stdin ---

  @impl true
  def handle_call(
        {:write_stdin, data},
        _from,
        %{using_control: true, control_conn: conn_pid, tty_mode: tty_mode} = state
      )
      when conn_pid != nil do
    frame_data = Protocol.encode_stdin(data, tty_mode)

    reply =
      try do
        ControlConn.send_stdin(conn_pid, frame_data)
      catch
        :exit, _ -> {:error, :not_connected}
      end

    {:reply, reply, state}
  end

  def handle_call(
        {:write_stdin, data},
        _from,
        %{conn: conn, stream_ref: stream_ref, tty_mode: tty_mode} = state
      )
      when conn != nil do
    frame_data = Protocol.encode_stdin(data, tty_mode)
    :gun.ws_send(conn, stream_ref, {:binary, frame_data})
    {:reply, {:ok, conn}, state}
  end

  def handle_call({:write_stdin, _data}, _from, state) do
    {:reply, {:error, :not_connected}, state}
  end

  # --- Close stdin ---

  @impl true
  def handle_cast(
        :close_stdin,
        %{using_control: true, control_conn: conn_pid, tty_mode: false} = state
      )
      when conn_pid != nil do
    frame_data = Protocol.encode_stdin_eof()
    ControlConn.send_data(conn_pid, frame_data)
    {:noreply, state}
  end

  def handle_cast(:close_stdin, %{conn: conn, stream_ref: stream_ref, tty_mode: false} = state)
      when conn != nil do
    frame_data = Protocol.encode_stdin_eof()
    :gun.ws_send(conn, stream_ref, {:binary, frame_data})
    {:noreply, state}
  end

  def handle_cast(:close_stdin, state), do: {:noreply, state}

  # --- Resize ---

  def handle_cast(
        {:resize, rows, cols},
        %{using_control: true, control_conn: conn_pid, tty_mode: true} = state
      )
      when conn_pid != nil do
    message = Jason.encode!(%{type: "resize", rows: rows, cols: cols})
    ControlConn.send_text(conn_pid, message)
    {:noreply, state}
  end

  def handle_cast(
        {:resize, rows, cols},
        %{conn: conn, stream_ref: stream_ref, tty_mode: true} = state
      )
      when conn != nil do
    message = Jason.encode!(%{type: "resize", rows: rows, cols: cols})
    :gun.ws_send(conn, stream_ref, {:text, message})
    {:noreply, state}
  end

  def handle_cast({:resize, _, _}, state), do: {:noreply, state}

  # --- Terminate ---

  @impl true
  def terminate(_reason, %{using_control: true, control_conn: conn_pid, sprite: sprite})
      when conn_pid != nil do
    Control.checkin(sprite, conn_pid)
    :ok
  end

  def terminate(_reason, %{conn: conn}) when conn != nil do
    :gun.close(conn)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  # Private helpers

  defp handle_binary_frame(data, %{tty_mode: true, owner: owner, ref: ref} = state) do
    send(owner, {:stdout, %{ref: ref}, data})
    {:noreply, state}
  end

  defp handle_binary_frame(data, %{tty_mode: false, owner: owner, ref: ref} = state) do
    case Protocol.decode(data) do
      {:stdout, payload} ->
        send(owner, {:stdout, %{ref: ref}, payload})
        {:noreply, state}

      {:stderr, payload} ->
        send(owner, {:stderr, %{ref: ref}, payload})
        {:noreply, state}

      {:exit, code} ->
        if state.using_control do
          # In control mode, store exit code but DON'T stop.
          # Wait for op.complete to ensure proper sequencing.
          send(owner, {:exit, %{ref: ref}, code})
          {:noreply, %{state | exit_code: code}}
        else
          send(owner, {:exit, %{ref: ref}, code})

          if state.conn do
            :gun.ws_send(state.conn, state.stream_ref, :close)
          end

          {:stop, :normal, %{state | exit_code: code}}
        end

      {:stdin_eof, _} ->
        {:noreply, state}

      {:unknown, _} ->
        {:noreply, state}
    end
  end

  defp handle_text_frame(json, %{owner: owner, ref: ref} = state) do
    case Jason.decode(json) do
      {:ok, %{"type" => "session_info"} = message} ->
        handle_session_info(message, state)

      {:ok, %{"type" => "port", "port" => port}} ->
        send(owner, {:port, %{ref: ref}, port})
        {:noreply, state}

      {:ok, %{"type" => "exit", "exit_code" => code}}
      when not (is_integer(code) and code in 0..255) ->
        protocol_error(state, :invalid_exit_code)

      {:ok, %{"type" => "exit"} = message} ->
        code = Map.get(message, "exit_code", 0)

        if state.using_control do
          send(owner, {:exit, %{ref: ref}, code})
          {:noreply, %{state | exit_code: code}}
        else
          send(owner, {:exit, %{ref: ref}, code})

          if state.conn do
            :gun.ws_send(state.conn, state.stream_ref, :close)
          end

          {:stop, :normal, %{state | exit_code: code}}
        end

      _ ->
        {:noreply, state}
    end
  end

  # Only provider control metadata establishes this identity. Never infer it
  # from stdout, process argv, or a session listing that may contain neighbors.
  defp handle_session_info(_message, %{exit_code: code} = state) when not is_nil(code),
    do: {:noreply, state}

  defp handle_session_info(message, %{report_session_info: true} = state) do
    case {normalize_session_id(message["session_id"]), state.session_id} do
      {{:ok, id}, nil} ->
        send(state.owner, {:session_info, %{ref: state.ref}, id})
        {:noreply, %{state | session_id: id}}

      {{:ok, id}, id} ->
        {:noreply, state}

      {{:ok, _other}, _original} ->
        protocol_error(state, :conflicting_session_info)

      {:error, _} ->
        protocol_error(state, :invalid_session_info)
    end
  end

  defp handle_session_info(_message, state), do: {:noreply, state}

  defp normalize_session_id(id) when is_integer(id) and id > 0,
    do: {:ok, Integer.to_string(id)}

  defp normalize_session_id(id) when is_binary(id) and byte_size(id) in 1..256 do
    if Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, id), do: {:ok, id}, else: :error
  end

  defp normalize_session_id(_), do: :error

  defp protocol_error(state, reason) do
    send(state.owner, {:error, %{ref: state.ref}, reason})

    # An active control operation must not be returned to the reusable pool.
    # The pool monitors this connection and removes it when it closes.
    state =
      if state.using_control and is_pid(state.control_conn) do
        ControlConn.close(state.control_conn)
        %{state | control_conn: nil}
      else
        state
      end

    {:stop, :normal, Map.put(state, :terminal_error, reason)}
  end

  defp handle_close_frame(_code, _reason, %{exit_code: nil} = state) do
    state = drain_pending_frames(state)

    if state.exit_code == nil and is_nil(Map.get(state, :terminal_error)) do
      send(state.owner, {:error, %{ref: state.ref}, :closed_before_exit})
    end

    {:stop, :normal, state}
  end

  defp handle_close_frame(_code, _reason, state) do
    {:stop, :normal, state}
  end

  defp collect_output(cmd, acc, stderr_to_stdout, timeout) do
    ref = cmd.ref

    receive do
      {:stdout, %{ref: ^ref}, data} ->
        collect_output(cmd, acc <> data, stderr_to_stdout, timeout)

      {:stderr, %{ref: ^ref}, data} when stderr_to_stdout ->
        collect_output(cmd, acc <> data, stderr_to_stdout, timeout)

      {:stderr, %{ref: ^ref}, _data} ->
        collect_output(cmd, acc, stderr_to_stdout, timeout)

      {:exit, %{ref: ^ref}, code} ->
        {acc, code}

      {:error, %{ref: ^ref}, reason} ->
        raise "Command failed: #{inspect(reason)}"
    after
      timeout ->
        raise Sprites.Error.TimeoutError, timeout: timeout
    end
  end

  # Drain any pending WebSocket frames from the mailbox.
  # Called when a connection closes to pick up exit frames that may have arrived
  # but not yet been processed (race between data frames and connection close).
  defp drain_pending_frames(%{conn: conn} = state) do
    receive do
      {:gun_ws, ^conn, _stream_ref, {:binary, data}} ->
        case handle_binary_frame(data, state) do
          {:noreply, state} -> drain_pending_frames(state)
          {:stop, :normal, state} -> state
        end

      {:gun_ws, ^conn, _stream_ref, {:text, json}} ->
        case handle_text_frame(json, state) do
          {:noreply, state} -> drain_pending_frames(state)
          {:stop, :normal, state} -> state
        end
    after
      0 -> state
    end
  end

  defp drain_pending_frames(state), do: state

  # Read the response body from a failed HTTP response
  defp read_response_body(_conn, _stream_ref, :fin), do: ""

  defp read_response_body(conn, stream_ref, :nofin) do
    receive do
      {:gun_data, ^conn, ^stream_ref, :fin, data} ->
        data

      {:gun_data, ^conn, ^stream_ref, :nofin, data} ->
        data <> read_response_body(conn, stream_ref, :nofin)
    after
      5_000 ->
        ""
    end
  end
end
