defmodule MastheadCli.Remote.Login do
  @moduledoc """
  Logs the CLI in through the browser. The person says yes on Masthead, which sends the
  browser back to a listener on 127.0.0.1 with a one-time code; the CLI trades it for a
  token of its own. PKCE: the code only works with a verifier that never left here.
  """

  alias MastheadCli.Remote.Api

  @timeout :timer.minutes(5)

  defmodule Callback do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%{request_path: "/callback"} = conn, opts) do
      params = fetch_query_params(conn).query_params

      # Anything that doesn't know the state isn't our browser: keep waiting for it.
      if Plug.Crypto.secure_compare(params["state"] || "", opts[:state]) do
        {answer, text} =
          case params do
            %{"code" => code} -> {{:code, code}, "The Masthead CLI is logged in."}
            _ -> {:cancelled, "The login was cancelled."}
          end

        conn = page(conn, 200, text)
        send(opts[:to], {:login, answer})
        conn
      else
        page(conn, 400, "This isn't the login the CLI is waiting for.")
      end
    end

    def call(conn, _opts), do: send_resp(conn, 404, "")

    defp page(conn, status, text) do
      conn
      |> put_resp_content_type("text/html")
      |> put_resp_header("connection", "close")
      |> send_resp(status, """
      <!doctype html><meta charset="utf-8"><title>Masthead CLI</title>
      <body style="font: 16px system-ui; display: grid; place-items: center; height: 90vh">
      <p>#{text} You can close this tab.</p>
      """)
    end
  end

  @doc """
  Runs the login on `host`. `show` gets the address to open; it opens a browser too, or
  not. Returns `{:ok, %{"token" => token, "email" => email}}` or `{:error, reason}`.
  """
  def run(host, show, timeout \\ @timeout) when is_function(show, 1) do
    verifier = random()
    state = random()

    {:ok, server} =
      Bandit.start_link(
        plug: {Callback, state: state, to: self()},
        ip: {127, 0, 0, 1},
        port: 0,
        startup_log: false
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    show.(authorize_url(host, port, state, verifier))

    answer =
      receive do
        {:login, answer} -> answer
      after
        timeout -> :timeout
      end

    # Stopping lets the browser's page finish first.
    Supervisor.stop(server)

    case answer do
      {:code, code} ->
        body = %{code: code, verifier: verifier, device: device()}

        with {:error, :unauthorized} <- Api.post(host, nil, "/login", body),
             do: {:error, "#{host} did not take the login."}

      :cancelled ->
        {:error, "The login was cancelled in the browser."}

      :timeout ->
        {:error, "Gave up waiting for the browser."}
    end
  end

  def authorize_url(host, port, state, verifier) do
    query = %{
      port: port,
      state: state,
      code_challenge: Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false),
      device: device()
    }

    host <> "/cli/authorize?" <> URI.encode_query(query)
  end

  defp random, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp device do
    {:ok, name} = :inet.gethostname()
    to_string(name)
  end
end
