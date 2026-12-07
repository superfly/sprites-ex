defmodule Sprites.Automation do
  @moduledoc """
  Automation management for sprites.

  An automation runs an action on a cron schedule: it either wakes the sprite
  or runs a command in it. Each sprite holds a small number of named
  automations (10 by default). Automations are available on Sprites 2 sprites
  only.
  """

  alias Sprites.{Client, Sprite}

  defmodule Trigger do
    @moduledoc """
    When an automation fires.

    ## Fields

      * `:type` - Trigger type: "cron"
      * `:expression` - Five-field cron expression (e.g., "0 9 * * MON-FRI")
      * `:timezone` - IANA time zone the expression matches in (default "UTC").
        The time zone of an existing automation cannot be changed; delete and
        recreate it instead.
    """
    @type t :: %__MODULE__{
            type: String.t() | nil,
            expression: String.t() | nil,
            timezone: String.t() | nil
          }

    defstruct type: "cron", expression: nil, timezone: nil

    @doc """
    Creates a trigger from a map.
    """
    @spec from_map(map()) :: t()
    def from_map(map) when is_map(map) do
      %__MODULE__{
        type: Map.get(map, "type") || Map.get(map, :type),
        expression: Map.get(map, "expression") || Map.get(map, :expression),
        timezone: Map.get(map, "timezone") || Map.get(map, :timezone)
      }
    end

    @doc """
    Converts a trigger to a map for JSON encoding.
    """
    @spec to_map(t()) :: map()
    def to_map(%__MODULE__{} = trigger) do
      %{}
      |> Sprites.Automation.maybe_put(:type, trigger.type)
      |> Sprites.Automation.maybe_put(:expression, trigger.expression)
      |> Sprites.Automation.maybe_put(:timezone, trigger.timezone)
    end
  end

  defmodule Action do
    @moduledoc """
    What an automation does when it fires.

    ## Fields

      * `:type` - "wake" ensures the sprite is awake; "exec" wakes it if needed
        and runs `:argv`
      * `:argv` - Command and arguments (exec only, 1 to 128 strings)
      * `:after` - Exec only: "none" (default), "sleep_if_woken", or "sleep"
      * `:timeout` - Optional duration in seconds, 1 to 86400. Exec cancels the
        command after it (default 300); wake keeps the sprite awake for it.
    """
    @type t :: %__MODULE__{
            type: String.t() | nil,
            argv: [String.t()] | nil,
            after: String.t() | nil,
            timeout: pos_integer() | nil
          }

    defstruct [:type, :argv, :after, :timeout]

    @doc """
    Creates an action from a map.
    """
    @spec from_map(map()) :: t()
    def from_map(map) when is_map(map) do
      %__MODULE__{
        type: Map.get(map, "type") || Map.get(map, :type),
        argv: Map.get(map, "argv") || Map.get(map, :argv),
        after: Map.get(map, "after") || Map.get(map, :after),
        timeout: Map.get(map, "timeout") || Map.get(map, :timeout)
      }
    end

    @doc """
    Converts an action to a map for JSON encoding.
    """
    @spec to_map(t()) :: map()
    def to_map(%__MODULE__{} = action) do
      %{}
      |> Sprites.Automation.maybe_put(:type, action.type)
      |> Sprites.Automation.maybe_put(:argv, action.argv)
      |> Sprites.Automation.maybe_put(:after, action.after)
      |> Sprites.Automation.maybe_put(:timeout, action.timeout)
    end
  end

  @doc """
  A named automation and its run history.

  ## Fields

    * `:id` - Unique automation identifier
    * `:name` - Automation name, unique per sprite
    * `:when` - `Sprites.Automation.Trigger`
    * `:action` - `Sprites.Automation.Action`
    * `:enabled` - False while paused; manual runs still work
    * `:created_at`, `:updated_at` - DateTime
    * `:next_run_at` - Next cron time (DateTime), or nil while paused
    * `:next_runs` - Up to five upcoming cron times (DateTime)
    * `:last_scheduled_at` - Latest occurrence the scheduler considered
    * `:last_triggered_at` - When the automation last fired
    * `:last_skipped_at` - Latest occurrence skipped, because it was over an
      hour late or an earlier batch was still active
    * `:last_skip_reason` - Why the latest occurrence was skipped
    * `:last_finished_at` - When the latest exec completed
    * `:last_exit_code` - Latest exec exit code
    * `:last_error` - Latest exec failure, if any
  """
  @type t :: %__MODULE__{
          id: String.t() | nil,
          name: String.t() | nil,
          when: Trigger.t() | nil,
          action: Action.t() | nil,
          enabled: boolean() | nil,
          created_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil,
          next_run_at: DateTime.t() | nil,
          next_runs: [DateTime.t()],
          last_scheduled_at: DateTime.t() | nil,
          last_triggered_at: DateTime.t() | nil,
          last_skipped_at: DateTime.t() | nil,
          last_skip_reason: String.t() | nil,
          last_finished_at: DateTime.t() | nil,
          last_exit_code: integer() | nil,
          last_error: String.t() | nil
        }

  defstruct [
    :id,
    :name,
    :when,
    :action,
    :enabled,
    :created_at,
    :updated_at,
    :next_run_at,
    :last_scheduled_at,
    :last_triggered_at,
    :last_skipped_at,
    :last_skip_reason,
    :last_finished_at,
    :last_exit_code,
    :last_error,
    next_runs: []
  ]

  @put_keys [:when, :action, :enabled, "when", "action", "enabled"]

  @timestamp_fields [
    :created_at,
    :updated_at,
    :next_run_at,
    :last_scheduled_at,
    :last_triggered_at,
    :last_skipped_at,
    :last_finished_at
  ]

  @doc """
  Creates an automation from a map.
  """
  @spec from_map(map()) :: t()
  def from_map(map) when is_map(map) do
    timestamps =
      Enum.map(@timestamp_fields, fn field -> {field, parse_datetime(field(map, field))} end)

    struct(
      %__MODULE__{
        id: field(map, :id),
        name: field(map, :name),
        when: map |> field(:when) |> nested(Trigger),
        action: map |> field(:action) |> nested(Action),
        enabled: field(map, :enabled),
        next_runs: Enum.map(field(map, :next_runs) || [], &parse_datetime/1),
        last_skip_reason: field(map, :last_skip_reason),
        last_exit_code: field(map, :last_exit_code),
        last_error: field(map, :last_error)
      },
      timestamps
    )
  end

  @doc """
  Lists the automations on a sprite.

  ## Examples

      {:ok, automations} = Sprites.Automation.list(sprite)
  """
  @spec list(Sprite.t()) :: {:ok, [t()]} | {:error, term()}
  def list(%Sprite{client: client, name: name}) do
    list_by_name(client, name)
  end

  @doc """
  Lists the automations on a sprite by name.
  """
  @spec list_by_name(Client.t(), String.t()) :: {:ok, [t()]} | {:error, term()}
  def list_by_name(%Client{} = client, name) when is_binary(name) do
    case Req.get(client.req, url: base_path(name)) do
      {:ok, %{status: status, body: %{"data" => data}}} when status in 200..299 ->
        {:ok, Enum.map(data, &from_map/1)}

      response ->
        handle_error(response)
    end
  end

  @doc """
  Gets a named automation.

  Returns `{:error, {:not_found, body}}` if the automation does not exist.

  ## Examples

      {:ok, automation} = Sprites.Automation.get(sprite, "nightly")
  """
  @spec get(Sprite.t(), String.t()) :: {:ok, t()} | {:error, term()}
  def get(%Sprite{client: client, name: name}, automation_name) do
    get_by_name(client, name, automation_name)
  end

  @doc """
  Gets a named automation by sprite name.
  """
  @spec get_by_name(Client.t(), String.t(), String.t()) :: {:ok, t()} | {:error, term()}
  def get_by_name(%Client{} = client, name, automation_name) when is_binary(name) do
    case Req.get(client.req, url: automation_path(name, automation_name)) do
      {:ok, %{status: status, body: %{"data" => data}}} when status in 200..299 ->
        {:ok, from_map(data)}

      response ->
        handle_error(response)
    end
  end

  @doc """
  Creates or updates a named automation.

  `attrs` is a map or keyword list with any of:

    * `:when` - `Sprites.Automation.Trigger` or map. Required when creating.
    * `:action` - `Sprites.Automation.Action` or map. Defaults to wake when
      creating.
    * `:enabled` - Boolean. Defaults to true when creating; false pauses
      scheduled runs.

  Fields left out keep their current values. A supplied `:when` or `:action`
  replaces the whole object, except that a `:when` without `:timezone` keeps
  the current zone. Any other key raises `ArgumentError`.

  Returns `{:error, {:invalid_automation, body}}` when the API rejects the
  automation (for example, a bad cron expression or a time zone change).

  ## Examples

      {:ok, automation} =
        Sprites.Automation.put(sprite, "nightly",
          when: %Sprites.Automation.Trigger{expression: "0 3 * * *", timezone: "America/New_York"},
          action: %Sprites.Automation.Action{type: "exec", argv: ["/app/backup.sh"], after: "sleep"}
        )

      # Pause it
      {:ok, _} = Sprites.Automation.put(sprite, "nightly", enabled: false)
  """
  @spec put(Sprite.t(), String.t(), map() | keyword()) :: {:ok, t()} | {:error, term()}
  def put(%Sprite{client: client, name: name}, automation_name, attrs) do
    put_by_name(client, name, automation_name, attrs)
  end

  @doc """
  Creates or updates a named automation by sprite name. See `put/3`.
  """
  @spec put_by_name(Client.t(), String.t(), String.t(), map() | keyword()) ::
          {:ok, t()} | {:error, term()}
  def put_by_name(%Client{} = client, name, automation_name, attrs)
      when is_binary(name) and (is_map(attrs) or is_list(attrs)) do
    case Req.put(client.req, url: automation_path(name, automation_name), json: to_body(attrs)) do
      {:ok, %{status: status, body: %{"data" => data}}} when status in 200..299 ->
        {:ok, from_map(data)}

      response ->
        handle_error(response)
    end
  end

  @doc """
  Deletes a named automation.

  ## Examples

      :ok = Sprites.Automation.delete(sprite, "nightly")
  """
  @spec delete(Sprite.t(), String.t()) :: :ok | {:error, term()}
  def delete(%Sprite{client: client, name: name}, automation_name) do
    delete_by_name(client, name, automation_name)
  end

  @doc """
  Deletes a named automation by sprite name.
  """
  @spec delete_by_name(Client.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def delete_by_name(%Client{} = client, name, automation_name) when is_binary(name) do
    case Req.delete(client.req, url: automation_path(name, automation_name)) do
      {:ok, %{status: status}} when status in 200..299 ->
        :ok

      response ->
        handle_error(response)
    end
  end

  @doc """
  Runs a named automation now, even while it is paused.

  The API accepts the run and returns before the action completes; read the
  automation later to see `:last_triggered_at`, `:last_exit_code` and
  `:last_error`.

  ## Examples

      {:ok, automation} = Sprites.Automation.run(sprite, "nightly")
  """
  @spec run(Sprite.t(), String.t()) :: {:ok, t()} | {:error, term()}
  def run(%Sprite{client: client, name: name}, automation_name) do
    run_by_name(client, name, automation_name)
  end

  @doc """
  Runs a named automation now by sprite name. See `run/2`.
  """
  @spec run_by_name(Client.t(), String.t(), String.t()) :: {:ok, t()} | {:error, term()}
  def run_by_name(%Client{} = client, name, automation_name) when is_binary(name) do
    case Req.post(client.req, url: automation_path(name, automation_name) <> "/run") do
      {:ok, %{status: status, body: %{"data" => data}}} when status in 200..299 ->
        {:ok, from_map(data)}

      response ->
        handle_error(response)
    end
  end

  @doc false
  # Shared by the nested structs' to_map/1: drops nil values so the API keeps
  # its defaults and, on update, the current values.
  def maybe_put(map, _key, nil), do: map
  def maybe_put(map, key, value), do: Map.put(map, key, value)

  # Path to a sprite's automation collection.
  defp base_path(name), do: "/v1/sprites/#{Sprites.Path.encode_segment(name)}/automations"

  # Path to one named automation.
  defp automation_path(name, automation_name),
    do: base_path(name) <> "/" <> Sprites.Path.encode_segment(automation_name)

  # Builds the PUT body from attrs, sending only the keys the caller set.
  # Raises on unknown keys so a typo like `enable: false` is not sent as a
  # no-op update.
  defp to_body(attrs) do
    attrs = Map.new(attrs)

    case Enum.reject(Map.keys(attrs), &(&1 in @put_keys)) do
      [] -> :ok
      keys -> raise ArgumentError, "unknown automation attrs: #{inspect(keys)}"
    end

    %{}
    |> maybe_put(:when, attrs |> field(:when) |> encode_nested(Trigger))
    |> maybe_put(:action, attrs |> field(:action) |> encode_nested(Action))
    |> maybe_put(:enabled, field(attrs, :enabled))
  end

  # Maps a non-success response or transport failure to an error tuple. Only a
  # 400 whose code is invalid_automation gets that tag; other 400s, such as
  # not_provider_sprite on a sprite that is not Sprites 2, stay api_error.
  defp handle_error(
         {:ok, %{status: 400, body: %{"error" => %{"code" => "invalid_automation"}} = body}}
       ),
       do: {:error, {:invalid_automation, body}}

  defp handle_error({:ok, %{status: 404, body: body}}), do: {:error, {:not_found, body}}

  defp handle_error({:ok, %{status: status, body: body}}),
    do: {:error, {:api_error, status, body}}

  defp handle_error({:error, reason}), do: {:error, reason}

  # Reads a field from a map with string or atom keys. Uses Map.fetch so a
  # literal false (e.g. enabled: false) is not lost.
  defp field(map, key) do
    case Map.fetch(map, Atom.to_string(key)) do
      {:ok, value} -> value
      :error -> Map.get(map, key)
    end
  end

  defp nested(nil, _module), do: nil
  defp nested(map, module) when is_map(map), do: module.from_map(map)

  defp encode_nested(nil, _module), do: nil
  defp encode_nested(%module{} = struct, module), do: module.to_map(struct)
  defp encode_nested(map, _module) when is_map(map), do: map

  defp parse_datetime(nil), do: nil
  defp parse_datetime(%DateTime{} = dt), do: dt

  defp parse_datetime(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end
end
