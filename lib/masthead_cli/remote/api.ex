defmodule MastheadCli.Remote.Api do
  @moduledoc """
  Calls Masthead's API for the CLI (`/api/cli/v1`).

  Every call returns `{:ok, body}` (decoded JSON, or text), or `{:error, reason}`:
  `:unauthorized`, or a message to show. On OTP's own HTTP client, as an escript can't
  carry the certificate bundle most others bring along.
  """

  @timeout 120_000

  def get(host, token, path), do: request(:get, host, token, path, nil)
  def delete(host, token, path), do: request(:delete, host, token, path, nil)

  def post(host, token, path, body),
    do: request(:post, host, token, path, {"application/json", Jason.encode!(body)})

  @doc "Posts one file, as the multipart field `name`, with plain `fields` beside it."
  def post_file(host, token, path, name, {filename, content}, fields \\ %{}) do
    boundary = "masthead-" <> Base.encode16(:crypto.strong_rand_bytes(16))
    # What would end the quoted name, or the header, early.
    filename = String.replace(filename, ~r/["\\\r\n]/, "_")

    parts =
      for {key, value} <- fields do
        "--#{boundary}\r\ncontent-disposition: form-data; name=\"#{key}\"\r\n\r\n#{value}\r\n"
      end

    body = [
      parts,
      "--#{boundary}\r\n",
      "content-disposition: form-data; name=\"#{name}\"; filename=\"#{filename}\"\r\n",
      "content-type: application/octet-stream\r\n\r\n",
      content,
      "\r\n--#{boundary}--\r\n"
    ]

    type = "multipart/form-data; boundary=#{boundary}"
    request(:post, host, token, path, {type, IO.iodata_to_binary(body)})
  end

  defp request(method, host, token, path, body) do
    {:ok, _} = Application.ensure_all_started([:inets, :ssl])
    url = String.to_charlist(host <> "/api/cli/v1" <> path)

    headers =
      [{~c"accept", ~c"application/json"}, {~c"user-agent", user_agent()}] ++
        if token, do: [{~c"authorization", String.to_charlist("Bearer " <> token)}], else: []

    request =
      case body do
        nil -> {url, headers}
        {type, content} -> {url, headers, String.to_charlist(type), content}
      end

    # Never follow a redirect: it would take the token along to wherever it points.
    http = [timeout: @timeout, connect_timeout: 15_000, autoredirect: false] ++ ssl(host)

    case :httpc.request(method, request, http, body_format: :binary) do
      {:ok, {{_, status, _}, headers, body}} -> answer(status, headers, body, host)
      {:error, reason} -> {:error, "Could not reach #{host}: #{explain(reason)}"}
    end
  end

  defp ssl("https://" <> _) do
    [
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        depth: 5,
        customize_hostname_check: [
          match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
        ]
      ]
    ]
  end

  defp ssl(_http), do: []

  defp answer(401, _headers, _body, _host), do: {:error, :unauthorized}
  defp answer(204, _headers, _body, _host), do: {:ok, nil}

  defp answer(status, headers, body, _host) when status in 200..299 do
    if json?(headers), do: Jason.decode(body), else: {:ok, body}
  end

  defp answer(413, _headers, _body, _host),
    do: {:error, "That is too large to send (8 MB at most)."}

  defp answer(status, _headers, body, host) do
    case Jason.decode(body) do
      {:ok, %{"error" => why}} when is_binary(why) ->
        {:error, why}

      _ when status in 300..399 ->
        {:error, "#{host} sends the CLI elsewhere; is it the right host?"}

      _ when status == 404 ->
        {:error, "#{host} doesn't have the CLI's API; is it the right host?"}

      _ ->
        {:error, "#{host} answered with HTTP #{status}."}
    end
  end

  defp json?(headers) do
    Enum.any?(headers, fn {key, value} ->
      key == ~c"content-type" and String.starts_with?(to_string(value), "application/json")
    end)
  end

  defp explain({:failed_connect, details}) do
    case List.keyfind(details, :inet, 0) do
      {:inet, _, :econnrefused} -> "nothing is listening there"
      {:inet, _, :nxdomain} -> "there is no such host"
      {:inet, _, reason} -> inspect(reason)
      _ -> inspect(details)
    end
  end

  defp explain(:timeout), do: "it took too long to answer"
  defp explain(reason), do: inspect(reason)

  defp user_agent do
    {_, os} = :os.type()
    ~c"masthead-cli/#{MastheadCli.CLI.version()} (#{os})"
  end
end
