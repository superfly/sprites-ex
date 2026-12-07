defmodule Sprites.AutomationTest do
  use ExUnit.Case, async: true

  alias Sprites.Automation
  alias Sprites.Automation.{Action, Trigger}

  @automation %{
    "id" => "auto_123",
    "name" => "nightly",
    "when" => %{"type" => "cron", "expression" => "0 3 * * *", "timezone" => "UTC"},
    "action" => %{
      "type" => "exec",
      "argv" => ["/app/backup.sh"],
      "after" => "sleep",
      "timeout" => 600
    },
    "enabled" => false,
    "created_at" => "2026-12-01T10:00:00Z",
    "updated_at" => "2026-12-02T10:00:00Z",
    "next_run_at" => nil,
    "next_runs" => ["2026-12-05T03:00:00Z", "2026-12-06T03:00:00Z"],
    "last_triggered_at" => "2026-12-04T03:00:00Z",
    "last_finished_at" => "2026-12-04T03:00:05Z",
    "last_exit_code" => 0,
    "last_error" => nil
  }

  setup do
    client = Sprites.new("test-token", base_url: "https://api.example.test")
    client = %{client | req: Req.merge(client.req, plug: {Req.Test, __MODULE__})}
    %{client: client, sprite: Sprites.sprite(client, "my-sprite")}
  end

  describe "from_map/1" do
    test "decodes nested structs, timestamps and false values" do
      automation = Automation.from_map(@automation)

      assert %Automation{
               id: "auto_123",
               name: "nightly",
               enabled: false,
               last_exit_code: 0,
               next_run_at: nil,
               when: %Trigger{type: "cron", expression: "0 3 * * *", timezone: "UTC"},
               action: %Action{
                 type: "exec",
                 argv: ["/app/backup.sh"],
                 after: "sleep",
                 timeout: 600
               }
             } = automation

      assert automation.created_at == ~U[2026-12-01 10:00:00Z]
      assert automation.last_finished_at == ~U[2026-12-04 03:00:05Z]
      assert automation.next_runs == [~U[2026-12-05 03:00:00Z], ~U[2026-12-06 03:00:00Z]]
    end
  end

  describe "list/1" do
    test "returns automations", %{sprite: sprite} do
      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.method == "GET"
        assert conn.request_path == "/v1/sprites/my-sprite/automations"
        Req.Test.json(conn, %{"data" => [@automation]})
      end)

      assert {:ok, [%Automation{name: "nightly"}]} = Automation.list(sprite)
      assert {:ok, [%Automation{name: "nightly"}]} = Sprites.list_automations(sprite)
    end
  end

  describe "get/2" do
    test "returns the automation and encodes the name", %{sprite: sprite} do
      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.method == "GET"
        assert conn.request_path == "/v1/sprites/my-sprite/automations/a%2Fb"
        Req.Test.json(conn, %{"data" => @automation})
      end)

      assert {:ok, %Automation{id: "auto_123"}} = Automation.get(sprite, "a/b")
    end

    test "returns not_found on a 404 response", %{sprite: sprite} do
      body = %{"error" => %{"code" => "not_found", "message" => "automation not found"}}

      Req.Test.stub(__MODULE__, fn conn ->
        conn |> Plug.Conn.put_status(404) |> Req.Test.json(body)
      end)

      assert {:error, {:not_found, ^body}} = Sprites.get_automation(sprite, "missing")
    end
  end

  describe "put/3" do
    test "sends structs as JSON and drops unset fields", %{sprite: sprite} do
      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.method == "PUT"
        assert conn.request_path == "/v1/sprites/my-sprite/automations/nightly"
        {:ok, raw, conn} = Plug.Conn.read_body(conn)

        assert Jason.decode!(raw) == %{
                 "when" => %{"type" => "cron", "expression" => "0 3 * * *"},
                 "action" => %{"type" => "exec", "argv" => ["/app/backup.sh"]}
               }

        Req.Test.json(conn, %{"data" => @automation})
      end)

      assert {:ok, %Automation{name: "nightly"}} =
               Automation.put(sprite, "nightly",
                 when: %Trigger{expression: "0 3 * * *"},
                 action: %Action{type: "exec", argv: ["/app/backup.sh"]}
               )
    end

    test "sends enabled: false alone for a partial update", %{sprite: sprite} do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(raw) == %{"enabled" => false}
        Req.Test.json(conn, %{"data" => @automation})
      end)

      assert {:ok, %Automation{enabled: false}} =
               Sprites.put_automation(sprite, "nightly", %{enabled: false})
    end

    test "passes plain maps through", %{sprite: sprite} do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(raw) == %{"action" => %{"type" => "wake", "timeout" => 60}}
        Req.Test.json(conn, %{"data" => @automation})
      end)

      assert {:ok, _} = Automation.put(sprite, "nightly", action: %{type: "wake", timeout: 60})
    end

    test "returns invalid_automation on a 400 response", %{sprite: sprite} do
      body = %{"error" => %{"code" => "invalid_automation", "message" => "invalid cron"}}

      Req.Test.stub(__MODULE__, fn conn ->
        conn |> Plug.Conn.put_status(400) |> Req.Test.json(body)
      end)

      assert {:error, {:invalid_automation, ^body}} =
               Automation.put(sprite, "nightly", when: %Trigger{expression: "bad"})
    end

    test "returns api_error on other 400 responses", %{sprite: sprite} do
      body = %{"error" => %{"code" => "not_provider_sprite", "message" => "not Sprites 2"}}

      Req.Test.stub(__MODULE__, fn conn ->
        conn |> Plug.Conn.put_status(400) |> Req.Test.json(body)
      end)

      assert {:error, {:api_error, 400, ^body}} = Automation.put(sprite, "nightly", enabled: true)
      assert {:error, {:api_error, 400, ^body}} = Automation.list(sprite)
    end

    test "raises on unknown attrs without sending a request", %{sprite: sprite} do
      Req.Test.stub(__MODULE__, fn _conn -> flunk("no request expected") end)

      assert_raise ArgumentError, ~r/unknown automation attrs/, fn ->
        Automation.put(sprite, "nightly", enable: false)
      end
    end

    test "accepts string keys", %{sprite: sprite} do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(raw) == %{"enabled" => false}
        Req.Test.json(conn, %{"data" => @automation})
      end)

      assert {:ok, _} = Automation.put(sprite, "nightly", %{"enabled" => false})
    end
  end

  describe "delete/2" do
    test "returns :ok on a 204 response", %{sprite: sprite} do
      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.method == "DELETE"
        assert conn.request_path == "/v1/sprites/my-sprite/automations/nightly"
        Plug.Conn.send_resp(conn, 204, "")
      end)

      assert :ok = Sprites.delete_automation(sprite, "nightly")
    end

    test "rejects empty and dot-segment names without sending a request", %{sprite: sprite} do
      Req.Test.stub(__MODULE__, fn _conn -> flunk("no request expected") end)

      for name <- ["", ".", ".."] do
        assert_raise ArgumentError, fn -> Automation.delete(sprite, name) end
        assert_raise ArgumentError, fn -> Automation.get(sprite, name) end
        assert_raise ArgumentError, fn -> Automation.put(sprite, name, enabled: false) end
        assert_raise ArgumentError, fn -> Automation.run(sprite, name) end
      end
    end
  end

  describe "run/2" do
    test "returns the automation on a 202 response", %{sprite: sprite} do
      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/v1/sprites/my-sprite/automations/nightly/run"

        conn
        |> Plug.Conn.put_status(202)
        |> Req.Test.json(%{"data" => @automation})
      end)

      assert {:ok, %Automation{name: "nightly"}} = Sprites.run_automation(sprite, "nightly")
    end

    test "returns api_error on other failures", %{sprite: sprite} do
      body = %{"error" => %{"code" => "automation_run_unavailable", "message" => "unavailable"}}

      Req.Test.stub(__MODULE__, fn conn ->
        conn |> Plug.Conn.put_status(503) |> Req.Test.json(body)
      end)

      assert {:error, {:api_error, 503, ^body}} = Automation.run(sprite, "nightly")
    end
  end
end
