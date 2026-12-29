defmodule MastheadCli.Remote.Config do
  @moduledoc """
  What the CLI remembers between runs, in `$XDG_CONFIG_HOME/masthead` (or
  `~/.config/masthead`):

    * `config.json`: the host, and the connected site.
    * `credentials.json`: a login token per host. Only the user can read it.

  The environment goes before the files, for CI and for agents working side by side:
  `MASTHEAD_HOST`, `MASTHEAD_TOKEN` and `MASTHEAD_SITE`.
  """

  @default_host "https://masthead.site"

  def default_host, do: @default_host

  @doc "`%{host: host, site: slug or nil}`."
  def load do
    saved = saved()
    host = env("MASTHEAD_HOST") || saved["host"] || @default_host
    # The connected site is one on the host it was connected on.
    site = if host == (saved["host"] || @default_host), do: saved["site"]
    %{host: normalize_host(host), site: env("MASTHEAD_SITE") || site}
  end

  @doc "Remembers the host and the connected site."
  def save(host, site) do
    write!("config.json", %{"host" => normalize_host(host), "site" => site})
  end

  def token(host), do: env("MASTHEAD_TOKEN") || read("credentials.json")[host]

  def save_token(host, token) do
    write!("credentials.json", Map.put(read("credentials.json"), host, token))
    path("credentials.json")
  end

  def delete_token(host),
    do: write!("credentials.json", Map.delete(read("credentials.json"), host))

  @doc "A host as typed: `localhost:4000/` and `masthead.site` get a scheme."
  def normalize_host(host) do
    host = String.trim_trailing(String.trim(host), "/")

    cond do
      host =~ ~r{^https?://} -> host
      host =~ ~r{^(localhost|127\.0\.0\.1)(:|$)} -> "http://" <> host
      true -> "https://" <> host
    end
  end

  defp saved, do: read("config.json")

  defp path(name) do
    base = env("XDG_CONFIG_HOME") || Path.join(System.user_home!(), ".config")
    Path.join([base, "masthead", name])
  end

  defp read(name) do
    with {:ok, body} <- File.read(path(name)),
         {:ok, %{} = map} <- Jason.decode(body) do
      map
    else
      _ -> %{}
    end
  end

  # Closed to others before the content goes in, and swapped in whole.
  defp write!(name, map) do
    path = path(name)
    File.mkdir_p!(Path.dirname(path))
    File.chmod!(Path.dirname(path), 0o700)
    tmp = path <> ".#{System.pid()}.tmp"
    File.write!(tmp, "")
    File.chmod!(tmp, 0o600)
    File.write!(tmp, Jason.encode!(map, pretty: true) <> "\n")
    File.rename!(tmp, path)
  end

  defp env(name) do
    case System.get_env(name) do
      value when value in [nil, ""] -> nil
      value -> value
    end
  end
end
