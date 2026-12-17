defmodule Sprites.ControlTest do
  use ExUnit.Case, async: true

  alias Sprites.{Client, Sprite, Control}

  describe "Client control_mode" do
    test "defaults to false" do
      client = Client.new("test-token")
      assert client.control_mode == false
    end

    test "can be set to true" do
      client = Client.new("test-token", control_mode: true)
      assert client.control_mode == true
    end

    test "can be explicitly set to false" do
      client = Client.new("test-token", control_mode: false)
      assert client.control_mode == false
    end
  end

  describe "Sprite.control_mode?/1" do
    test "reflects client control_mode setting" do
      client = Client.new("test-token", control_mode: true)
      sprite = Sprite.new(client, "my-sprite")
      assert Sprite.control_mode?(sprite) == true
    end

    test "returns false when client has control_mode disabled" do
      client = Client.new("test-token")
      sprite = Sprite.new(client, "my-sprite")
      assert Sprite.control_mode?(sprite) == false
    end
  end

  describe "Sprite.control_url/1" do
    test "builds correct URL with https base" do
      client = Client.new("test-token", base_url: "https://api.sprites.dev")
      sprite = Sprite.new(client, "my-sprite")
      assert Sprite.control_url(sprite) == "wss://api.sprites.dev/v1/sprites/my-sprite/control"
    end

    test "builds correct URL with http base" do
      client = Client.new("test-token", base_url: "http://localhost:8080")
      sprite = Sprite.new(client, "my-sprite")
      assert Sprite.control_url(sprite) == "ws://localhost:8080/v1/sprites/my-sprite/control"
    end

    test "encodes sprite name in URL" do
      client = Client.new("test-token", base_url: "https://api.sprites.dev")
      sprite = Sprite.new(client, "my sprite")

      assert Sprite.control_url(sprite) ==
               "wss://api.sprites.dev/v1/sprites/my%20sprite/control"
    end
  end

  describe "Control.control_supported?/1" do
    test "returns true by default for new sprites" do
      client = Client.new("test-token")
      sprite = Sprite.new(client, "supported-sprite-#{System.unique_integer([:positive])}")
      assert Control.control_supported?(sprite) == true
    end

    test "returns false after mark_unsupported" do
      client = Client.new("test-token")
      sprite = Sprite.new(client, "unsupported-sprite-#{System.unique_integer([:positive])}")

      Control.mark_unsupported(sprite)
      assert Control.control_supported?(sprite) == false
    end
  end

  describe "control state is scoped to the client's token" do
    test "mark_unsupported for one token does not affect another token" do
      name = "shared-name-#{System.unique_integer([:positive])}"
      first = Sprite.new(Client.new("token-a"), name)
      second = Sprite.new(Client.new("token-b"), name)

      Control.mark_unsupported(first)

      assert Control.control_supported?(first) == false
      assert Control.control_supported?(second) == true
    end

    test "checkout dials with the checking-out client's own token" do
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])

      {:ok, port} = :inet.port(listener)
      test_pid = self()
      server = spawn_link(fn -> reject_upgrades(listener, test_pid) end)
      :ok = :gen_tcp.controlling_process(listener, server)

      base_url = "http://127.0.0.1:#{port}"
      name = "shared-name-#{System.unique_integer([:positive])}"
      first = Sprite.new(Client.new("token-a", base_url: base_url), name)
      second = Sprite.new(Client.new("token-b", base_url: base_url), name)

      assert {:error, _} = Control.checkout(first)
      assert_receive {:upgrade_request, first_request}, 5_000
      assert first_request =~ "token-a"

      assert {:error, _} = Control.checkout(second)
      assert_receive {:upgrade_request, second_request}, 5_000
      assert second_request =~ "token-b"
      refute second_request =~ "token-a"

      Control.close(first)
      Control.close(second)
    end
  end

  # gun reconnects after the server closes, and ControlConn then closes that
  # connection before sending anything, so skip connections without a request.
  defp reject_upgrades(listener, test_pid) do
    {:ok, socket} = :gen_tcp.accept(listener)

    with {:ok, request} <- read_headers(socket, "") do
      send(test_pid, {:upgrade_request, request})

      :gen_tcp.send(
        socket,
        "HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
      )
    end

    :gen_tcp.close(socket)
    reject_upgrades(listener, test_pid)
  end

  defp read_headers(socket, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      with {:ok, data} <- :gen_tcp.recv(socket, 0, 5_000) do
        read_headers(socket, acc <> data)
      end
    end
  end

  describe "Sprites.new/2" do
    test "passes control_mode to client" do
      client = Sprites.new("test-token", control_mode: true)
      assert client.control_mode == true
    end
  end
end
