defmodule MastheadCli.FakeMasthead do
  @moduledoc """
  A stand-in for Masthead on a local port: tells the test what it was sent, and gives
  the answer the test set for that method and path.
  """
  @behaviour Plug
  import Plug.Conn

  def start!(answers) do
    server =
      ExUnit.Callbacks.start_supervised!(
        {Bandit,
         plug: {__MODULE__, {self(), answers}}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}"
  end

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, {test, answers}) do
    parsers = Plug.Parsers.init(parsers: [:json, :multipart], json_decoder: Jason, pass: ["*/*"])
    conn = Plug.Parsers.call(conn, parsers)

    params =
      Map.new(conn.body_params, fn
        {key, %Plug.Upload{} = file} -> {key, {file.filename, File.read!(file.path)}}
        pair -> pair
      end)

    path = String.replace_prefix(conn.request_path, "/api/cli/v1", "")
    send(test, {:request, conn.method, path, get_req_header(conn, "authorization"), params})

    case Map.get(answers, {conn.method, path}, {404, %{error: "no answer set"}}) do
      # A function answers by what it was sent.
      answer when is_function(answer) ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Jason.encode!(answer.(params)))

      {status, body} when is_binary(body) ->
        conn |> put_resp_content_type("text/markdown") |> send_resp(status, body)

      {status, body} ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, Jason.encode!(body))
    end
  end
end
