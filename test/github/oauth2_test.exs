defmodule BorsNG.GitHub.OAuth2Test do
  # Sets the app's environment and runs an HTTP server.
  use ExUnit.Case, async: false

  alias BorsNG.GitHub.OAuth2

  defmodule TokenPlug do
    import Plug.Conn

    def init(opts), do: opts

    # GitHub's token endpoint: a code it doesn't accept is answered with
    # status 200 and an `error` field.
    def call(%{method: "POST", request_path: "/login/oauth/access_token"} = conn, _opts) do
      {:ok, body, conn} = read_body(conn)

      case URI.decode_query(body)["code"] do
        "good" ->
          json(conn, 200, %{"access_token" => "t", "token_type" => "bearer", "scope" => ""})

        "bad" ->
          json(conn, 200, %{
            "error" => "bad_verification_code",
            "error_description" => "The code passed is incorrect or expired."
          })

        "empty" ->
          json(conn, 200, %{"token_type" => "bearer"})

        "down" ->
          json(conn, 503, %{"message" => "unavailable"})
      end
    end

    defp json(conn, status, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:plug_cowboy)
    ref = make_ref()
    {:ok, _} = Plug.Cowboy.http(TokenPlug, [], port: 0, ref: ref)
    root = "http://localhost:#{:ranch.get_port(ref)}"

    saved =
      for key <- [:html_github_root, BorsNG.GitHub.OAuth2],
          do: {key, Application.get_env(:bors, key)}

    saved_adapter = Application.get_env(:oauth2, :adapter)

    Application.put_env(:bors, :html_github_root, root)
    Application.put_env(:bors, BorsNG.GitHub.OAuth2, client_id: "id", client_secret: "secret")
    # As in production.
    Application.put_env(:oauth2, :adapter, Tesla.Adapter.Hackney)

    on_exit(fn ->
      for {key, value} <- saved do
        if value,
          do: Application.put_env(:bors, key, value),
          else: Application.delete_env(:bors, key)
      end

      if saved_adapter,
        do: Application.put_env(:oauth2, :adapter, saved_adapter),
        else: Application.delete_env(:oauth2, :adapter)

      Plug.Cowboy.shutdown(ref)
    end)

    :ok
  end

  test "a code GitHub accepts gives a client with its token" do
    assert {:ok, client} = OAuth2.get_token(code: "good")
    assert client.token.access_token == "t"
  end

  test "a code GitHub does not accept is an error, not a client without a token" do
    assert OAuth2.get_token(code: "bad") == {:error, {:github, "bad_verification_code"}}
  end

  test "an answer with no token is an error" do
    assert OAuth2.get_token(code: "empty") == {:error, :no_token}
  end

  test "an error status is an error" do
    assert OAuth2.get_token(code: "down") == {:error, {:status, 503}}
  end

  # As when the token exchange can't connect or times out.
  test "a request that gets no answer is an error with hackney's reason" do
    root = Application.get_env(:bors, :html_github_root)
    # Nothing listens on port 1.
    Application.put_env(:bors, :html_github_root, "http://localhost:1")
    on_exit(fn -> Application.put_env(:bors, :html_github_root, root) end)

    assert OAuth2.get_token(code: "good") == {:error, :econnrefused}
  end
end
