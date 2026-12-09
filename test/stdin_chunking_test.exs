defmodule Sprites.StdinChunkingTest do
  # Stdin goes out as one WebSocket message per Protocol.stdin_chunk_size/0
  # bytes, because the API closes the socket with 1009 when one is too large.
  use ExUnit.Case, async: true

  alias Sprites.{Command, ControlConn, Protocol}

  @mib 1024 * 1024
  @chunk 512 * 1024

  # A stand-in for the gun connection: forwards each ws_send frame to the test.
  defp start_fake_gun do
    test = self()

    spawn_link(fn ->
      fake_gun_loop(test)
    end)
  end

  defp fake_gun_loop(test) do
    receive do
      {:"$gen_cast", {:ws_send, _from, _stream_ref, frame}} ->
        send(test, {:frame, frame})
        fake_gun_loop(test)
    end
  end

  # Runs a Command GenServer on a crafted state without connecting.
  defp start_command(overrides) do
    state =
      Map.merge(
        %{
          owner: self(),
          ref: make_ref(),
          tty_mode: false,
          conn: nil,
          stream_ref: make_ref(),
          exit_code: nil,
          token: nil,
          sprite: nil,
          url: nil,
          using_control: false,
          control_conn: nil
        },
        overrides
      )

    pid = :proc_lib.spawn_link(fn -> :gen_server.enter_loop(Command, [], state) end)
    %Command{pid: pid, ref: state.ref}
  end

  # Runs a ControlConn GenServer on a fake gun connection without connecting.
  defp start_control_conn(gun) do
    state = %{conn: gun, stream_ref: make_ref(), owner: self(), op_active: true}
    :proc_lib.spawn_link(fn -> :gen_server.enter_loop(ControlConn, [], state) end)
  end

  # Collects frames until `count` have arrived.
  defp collect_frames(count) do
    for _ <- 1..count do
      assert_receive {:frame, {:binary, data}}, 5_000
      data
    end
  end

  # Checks stdin framing and size on every message and returns the payload.
  defp reassemble_framed(messages) do
    for message <- messages, into: <<>> do
      assert <<0, payload::binary>> = message
      assert byte_size(payload) <= @chunk
      payload
    end
  end

  # Polls fun until it returns true, flunking after 5 s.
  defp wait_until(fun, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met in time")

      true ->
        Process.sleep(1)
        wait_until(fun, deadline)
    end
  end

  test "the chunk size is well under the Sprites 2 frame limit" do
    assert Protocol.stdin_chunk_size() == @chunk
  end

  test "stdin_chunks splits in order and keeps an empty write as one message" do
    data = :crypto.strong_rand_bytes(@chunk * 2 + 3)
    chunks = Protocol.stdin_chunks(data)
    assert Enum.map(chunks, &byte_size/1) == [@chunk, @chunk, 3]
    assert IO.iodata_to_binary(chunks) == data
    assert Protocol.stdin_chunks(<<>>) == [<<>>]
    assert Protocol.stdin_chunks(:binary.copy(<<1>>, @chunk)) == [:binary.copy(<<1>>, @chunk)]
  end

  for mode <- [:direct, :control] do
    test "#{mode}: a 17 MiB write goes out as framed chunks, then EOF" do
      gun = start_fake_gun()

      cmd =
        case unquote(mode) do
          :direct -> start_command(%{conn: gun})
          :control -> start_command(%{using_control: true, control_conn: start_control_conn(gun)})
        end

      data = :crypto.strong_rand_bytes(17 * @mib)
      assert :ok = Command.write_stdin(cmd, data)
      Command.close_stdin(cmd)

      messages = collect_frames(34)
      assert reassemble_framed(messages) == data
      assert_receive {:frame, {:binary, <<4>>}}, 5_000
      refute_receive {:frame, _}, 50
    end

    test "#{mode}: TTY writes are chunked the same way, unframed" do
      gun = start_fake_gun()

      cmd =
        case unquote(mode) do
          :direct ->
            start_command(%{conn: gun, tty_mode: true})

          :control ->
            start_command(%{
              tty_mode: true,
              using_control: true,
              control_conn: start_control_conn(gun)
            })
        end

      data = :crypto.strong_rand_bytes(17 * @mib + 5)
      assert :ok = Command.write_stdin(cmd, data)
      Command.close_stdin(cmd)

      messages = collect_frames(35)
      assert Enum.all?(messages, &(byte_size(&1) <= @chunk))
      assert IO.iodata_to_binary(messages) == data
      refute_receive {:frame, _}, 50
    end
  end

  test "several writes stay in order" do
    gun = start_fake_gun()
    cmd = start_command(%{conn: gun})
    writes = [:crypto.strong_rand_bytes(3 * @mib + 7), "small", :crypto.strong_rand_bytes(@mib)]

    for w <- writes, do: assert(:ok = Command.write_stdin(cmd, w))
    Command.close_stdin(cmd)

    messages = collect_frames(7 + 1 + 2)
    assert reassemble_framed(messages) == IO.iodata_to_binary(writes)
    assert_receive {:frame, {:binary, <<4>>}}, 5_000
  end

  for mode <- [:direct, :control] do
    test "#{mode}: a write waits while the connection's send queue is backed up" do
      gun = start_fake_gun()

      cmd =
        case unquote(mode) do
          :direct -> start_command(%{conn: gun})
          :control -> start_command(%{using_control: true, control_conn: start_control_conn(gun)})
        end

      :erlang.suspend_process(gun)

      task = Task.async(fn -> Command.write_stdin(cmd, :crypto.strong_rand_bytes(4 * @mib)) end)
      Process.sleep(100)
      {:message_queue_len, queued} = Process.info(gun, :message_queue_len)
      assert queued <= 2, "#{queued} messages queued while the connection is stalled"
      assert Task.yield(task, 0) == nil

      :erlang.resume_process(gun)
      assert Task.await(task) == :ok
      assert reassemble_framed(collect_frames(8)) |> byte_size() == 4 * @mib
    end
  end

  test "a command that ends mid-write drops the rest and returns an error" do
    gun = start_fake_gun()
    cmd = start_command(%{conn: gun})
    :erlang.suspend_process(gun)

    task =
      Task.async(fn -> Command.write_stdin(cmd, :crypto.strong_rand_bytes(4 * @mib)) end)

    # The first message has gone out once gun has two queued.
    wait_until(fn -> Process.info(gun, :message_queue_len) == {:message_queue_len, 2} end)
    Process.unlink(cmd.pid)
    Process.exit(cmd.pid, :kill)
    :erlang.resume_process(gun)

    assert Task.await(task) == {:error, :not_connected}
  end
end
