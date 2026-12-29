defmodule MastheadCli.Remote do
  @moduledoc """
  The commands that work on Masthead itself rather than on a theme directory: logging
  in, making and connecting to a site, and building it with the platform's tools.

  They are made for AI agents as much as for people. What a command is asked for goes to
  stdout, everything about it to stderr, and the exit code says what went wrong:

      0  done
      1  Masthead said no, or can't be reached (why is on stderr)
      2  bad usage
      3  not logged in
      4  not connected to a site

  The tools and the instructions come from the server, so they can grow without a new
  CLI.
  """

  alias MastheadCli.{Packager, Term}
  alias MastheadCli.Remote.{Api, Config, Login}

  @commands ~w(login logout whoami status sites connect instructions tools call theme upload)

  # Bigger than what the server takes; said here before sending it all.
  @max_upload_bytes 8_000_000

  def commands, do: @commands

  @doc "Runs a command line and returns its exit code."
  def run(argv) do
    {command, args} = split(argv)

    case command(command, args) do
      :ok -> 0
      {:error, reason} -> report(reason)
    end
  end

  defp split(["sites", "create" | args]), do: {:create, args}
  defp split(["sites", "list" | args]), do: {:sites, args}
  defp split(["sites" | args]), do: {:sites, args}
  defp split(["theme", "push" | args]), do: {:push, args}
  defp split(["theme", "pull" | args]), do: {:pull, args}
  defp split(["theme", "list" | args]), do: {:themes, args}
  defp split(["theme", "use" | args]), do: {:use, args}
  defp split(["theme" | _]), do: {:theme, []}
  defp split([name | args]), do: {String.to_existing_atom(name), args}

  # ---- the login ----

  defp command(:login, args) do
    with {:ok, opts, []} <- parse(args, [host: :string, no_browser: :boolean], 0..0) do
      config = Config.load()
      host = if opts[:host], do: Config.normalize_host(opts[:host]), else: config.host

      with {:ok, %{"token" => token, "email" => email}} <-
             Login.run(host, &show_login(&1, opts[:no_browser])) do
        path = Config.save_token(host, token)
        site = if host == config.host, do: config.site
        Config.save(host, site)
        IO.puts("Logged in to #{host} as #{email}; the login is in #{path}.")

        unless site do
          IO.puts("Next: masthead sites list, or masthead sites create <address> --name \"…\".")
        end

        :ok
      end
    end
  end

  defp command(:logout, args) do
    with {:ok, _, []} <- parse(args, [], 0..0), {:ok, session} <- session([]) do
      # Already gone there is logged out too.
      case api(session, :delete, "/session") do
        result when result == {:ok, nil} or result == {:error, :unauthorized} ->
          Config.delete_token(session.host)
          IO.puts("Logged out of #{session.host}.")

        error ->
          error
      end
    end
  end

  defp command(:whoami, args) do
    with {:ok, _, []} <- parse(args, [], 0..0),
         {:ok, session} <- session([]),
         {:ok, me} <- api(session, :get, "/me") do
      IO.puts("#{me["email"]} (#{me["name"]}) on #{session.host}")
    end
  end

  defp command(:status, args) do
    with {:ok, opts, []} <- parse(args, [site: :string], 0..0) do
      IO.puts("Host:     #{Config.load().host}")

      with {:ok, session} <- session(opts), {:ok, me} <- api(session, :get, "/me") do
        IO.puts("Account:  #{me["email"]}")
        IO.puts("Site:     #{session.site || "none"}")
        if session.site, do: :ok, else: {:error, :not_connected}
      end
    end
  end

  # ---- sites ----

  defp command(:sites, args) do
    with {:ok, opts, []} <- parse(args, [json: :boolean], 0..0),
         {:ok, session} <- session([]),
         {:ok, sites} <- api(session, :get, "/sites") do
      cond do
        opts[:json] ->
          json(sites)

        sites == [] ->
          IO.puts("No sites yet: masthead sites create <address> --name \"…\"")

        true ->
          table(sites, &[&1["slug"], &1["name"], &1["url"], unless(&1["online"], do: "offline")])
      end
    end
  end

  defp command(:create, args) do
    strict = [name: :string, title: :string, description: :string]

    with {:ok, opts, [slug]} <- parse(args, strict, 1..1),
         {:ok, session} <- session([]),
         body = opts |> Map.new() |> Map.merge(%{slug: slug, name: opts[:name] || slug}),
         {:ok, site} <- api(session, :post, "/sites", body) do
      Config.save(session.host, site["slug"])
      IO.puts("Made #{site["name"]} at #{site["url"]}, and connected to it.")
      IO.puts("Next: masthead instructions")
    end
  end

  defp command(:connect, args) do
    with {:ok, _, [wanted]} <- parse(args, [], 1..1),
         {:ok, session} <- session([]),
         {:ok, sites} <- api(session, :get, "/sites"),
         {:ok, site} <- find_site(sites, wanted) do
      Config.save(session.host, site["slug"])
      IO.puts("Connected to #{site["name"]} (#{site["url"]}). Next: masthead instructions")
    end
  end

  # ---- building ----

  defp command(:instructions, args) do
    with {:ok, opts, []} <- parse(args, [site: :string], 0..0),
         {:ok, session} <- connected(opts),
         {:ok, text} <- api(session, :get, "/sites/#{session.site}/instructions") do
      IO.puts(String.trim_trailing(text))
    end
  end

  defp command(:tools, args) do
    with {:ok, opts, names} <- parse(args, [json: :boolean], 0..1),
         {:ok, session} <- session([]),
         {:ok, tools} <- api(session, :get, "/tools") do
      case {names, opts[:json]} do
        {[name], json?} -> show_tool(Enum.find(tools, &(&1["name"] == name)), name, json?)
        {[], true} -> json(tools)
        {[], _} -> table(tools, &[&1["name"], &1["kind"], first_sentence(&1["description"])])
      end
    end
  end

  defp command(:call, args) do
    with {:ok, opts, [tool | rest]} <- parse(args, [site: :string, body_file: :string], 1..2),
         {:ok, input} <- input(List.first(rest)),
         {:ok, input} <- put_body(input, opts[:body_file]),
         {:ok, session} <- connected(opts),
         path = "/sites/#{session.site}/call",
         {:ok, answer} <- api(session, :post, path, %{tool: tool, input: input}) do
      follow(session, answer["site"])
      json(answer["result"])
    end
  end

  defp command(:push, args) do
    strict = [
      site: :string,
      dir: :string,
      bump: :string,
      no_activate: :boolean,
      yes: :boolean
    ]

    # The check goes before packaging, which writes the new version to the manifest.
    with {:ok, opts, []} <- args |> default_bump() |> parse(strict, 0..0),
         {:ok, session} <- connected(opts),
         dir = Path.expand(opts[:dir] || "."),
         :ok <- if(opts[:yes], do: :ok, else: check_other_sites(session, dir)),
         {:ok, zip, summary} <- package(dir, opts[:bump]) do
      Enum.each(summary.warnings, &IO.puts(:stderr, Term.style("! #{&1}", ["33"])))
      fields = %{activate: is_nil(opts[:no_activate])}
      file = {Path.basename(summary.path), zip}

      with {:ok, %{"result" => theme}} <-
             api_file(session, "/sites/#{session.site}/theme", "theme", file, fields) do
        done = if theme["in_use"], do: "is on", else: "is installed, but not in use, on"
        IO.puts(:stderr, "#{theme["name"]} #{theme["version"]} #{done} #{session.site}.")
        json(theme)
      end
    end
  end

  defp command(:pull, args) do
    with {:ok, opts, refs} <- parse(args, [site: :string, dir: :string], 0..1),
         {:ok, session} <- connected(opts),
         query = if(refs == [], do: "", else: "?" <> URI.encode_query(theme: hd(refs))),
         {:ok, zip} <- api(session, :get, "/sites/#{session.site}/theme" <> query),
         {:ok, files, manifest} <- unpack(zip),
         dir = Path.expand(opts[:dir] || manifest["slug"]),
         :ok <- write_new(dir, files) do
      IO.puts("#{manifest["name"]} #{manifest["version"]} is in #{dir}.")
      IO.puts("Next: change it, and masthead theme push --dir #{dir} --bump")
    end
  end

  defp command(:themes, args) do
    strict = [site: :string, json: :boolean, marketplace: :boolean, search: :string]

    with {:ok, opts, []} <- parse(args, strict, 0..0),
         {:ok, session} <- connected(opts),
         {:ok, themes} <- themes(session, opts),
         do: show_themes(themes, opts[:json])
  end

  defp command(:use, args) do
    with {:ok, opts, [ref]} <- parse(args, [site: :string], 1..1),
         {:ok, session} <- connected(opts),
         {:ok, theme} <- tool(session, "use_theme", %{theme: ref}) do
      IO.puts(:stderr, "#{theme["name"]} #{theme["version"]} is on #{session.site}.")
      json(theme)
    end
  end

  defp command(:upload, args) do
    with {:ok, opts, paths} <- parse(args, [site: :string], 1..100),
         {:ok, files} <- read_files(paths),
         {:ok, session} <- connected(opts) do
      # What is stored by the time one fails is shown: it is there.
      {uploads, error} =
        Enum.reduce_while(files, {[], nil}, fn file, {uploads, nil} ->
          case api_file(session, "/sites/#{session.site}/uploads", "file", file, %{}) do
            {:ok, %{"result" => upload}} -> {:cont, {[upload | uploads], nil}}
            error -> {:halt, {uploads, error}}
          end
        end)

      if uploads != [] or is_nil(error), do: json(Enum.reverse(uploads))
      error || :ok
    end
  end

  defp command(:theme, _args),
    do: {:error, {:usage, "Usage: masthead theme list, use, push or pull."}}

  # ---- themes ----

  defp tool(session, name, input) do
    with {:ok, %{"result" => result}} <-
           api(session, :post, "/sites/#{session.site}/call", %{tool: name, input: input}),
         do: {:ok, result}
  end

  defp themes(session, opts) do
    search = Map.new(Keyword.take(opts, [:search]))

    if opts[:marketplace],
      do: list_themes(session, "marketplace", search),
      else: own_themes(session, search)
  end

  # What is yours and what the site has overlap; yours say more, so they go first.
  defp own_themes(session, search) do
    with {:ok, mine} <- list_themes(session, "mine", search),
         {:ok, installed} <- list_themes(session, "installed", search) do
      mine = Enum.map(mine, &Map.put(&1, "yours", true))
      {:ok, Enum.uniq_by(mine ++ installed, & &1["id"])}
    end
  end

  defp list_themes(session, from, search),
    do: tool(session, "list_themes", Map.put(search, :from, from))

  defp show_themes(themes, true), do: json(themes)
  defp show_themes([], _json?), do: IO.puts("No themes found.")

  defp show_themes(themes, _json?),
    do: table(themes, &[&1["slug"], &1["name"], &1["version"], &1["id"], notes(&1)])

  defp notes(theme) do
    [
      theme["in_use"] && "in use",
      theme["yours"] && "yours",
      theme["public"] && "in the marketplace"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end

  # An update is live at once on every site with the theme: say so before, not after.
  # It has to be a refusal, as an agent reads a warning when it is too late.
  defp check_other_sites(session, dir) do
    case read_slug(dir) do
      {:ok, slug} -> check_use(session, slug)
      # Not a theme yet, or a broken one: packaging says what is wrong.
      :error -> :ok
    end
  end

  defp read_slug(dir) do
    with {:ok, body} <- File.read(Path.join(dir, "manifest.json")),
         {:ok, %{"slug" => slug}} <- Jason.decode(body) do
      {:ok, slug}
    else
      _ -> :error
    end
  end

  defp check_use(session, slug) do
    with {:ok, mine} <- list_themes(session, "mine", %{}) do
      theme = Enum.find(mine, &(&1["slug"] == slug))
      theme |> other_sites(session.site) |> refuse_if_shared(slug)
    end
  end

  # {your other sites with the theme, how many of other people}
  defp other_sites(%{"used_by" => used}, site),
    do: {List.delete(used["sites"], site), used["others"]}

  defp other_sites(_not_pushed_before, _site), do: {[], 0}

  defp refuse_if_shared({[], 0}, _slug), do: :ok
  defp refuse_if_shared({sites, others}, slug), do: {:error, shared_message(slug, sites, others)}

  defp shared_message(slug, sites, others) do
    theirs = if others > 0, do: ["#{others} of other people"], else: []

    """
    #{slug} is also on other sites: #{Enum.join(sites ++ theirs, ", ")}.
    Pushing it changes them too, at once. Nothing was sent.
    To go ahead: the same command with --yes. To change only this site: give the theme
    another "slug" in manifest.json.\
    """
  end

  # The zip comes over the network, so its names are checked before one is written.
  defp unpack(zip) do
    with {:ok, files} <- :zip.unzip(zip, [:memory]),
         files = Enum.map(files, fn {name, content} -> {to_string(name), content} end),
         true <- Enum.all?(files, fn {name, _} -> match?({:ok, _}, Path.safe_relative(name)) end),
         {_, body} <- List.keyfind(files, "manifest.json", 0),
         {:ok, %{"slug" => slug} = manifest} <- Jason.decode(body),
         true <- slug =~ ~r/\A[a-z0-9][a-z0-9-]*\z/ do
      {:ok, files, manifest}
    else
      _ -> {:error, "What Masthead sent isn't a theme."}
    end
  end

  # Only into a new or empty directory: there may be work in the one that is there.
  defp write_new(dir, files) do
    case File.ls(dir) do
      {:ok, [_ | _]} -> {:error, "#{dir} isn't empty; --dir takes another directory."}
      {:error, :enotdir} -> {:error, "#{dir} is a file; --dir takes another directory."}
      _ -> Enum.each(files, &write_file(dir, &1))
    end
  end

  defp write_file(dir, {name, content}) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  # ---- where, and as whom ----

  defp session(opts) do
    config = Config.load()

    case Config.token(config.host) do
      nil -> {:error, {:logged_out, config.host}}
      token -> {:ok, %{host: config.host, token: token, site: opts[:site] || config.site}}
    end
  end

  defp connected(opts) do
    with {:ok, session} <- session(opts) do
      cond do
        is_nil(session.site) -> {:error, :not_connected}
        session.site =~ ~r/\A[A-Za-z0-9-]+\z/ -> {:ok, session}
        true -> {:error, {:usage, "#{inspect(session.site)} is no site's address."}}
      end
    end
  end

  defp api(session, :get, path), do: Api.get(session.host, session.token, path)
  defp api(session, :delete, path), do: Api.delete(session.host, session.token, path)
  defp api(session, :post, path, body), do: Api.post(session.host, session.token, path, body)

  defp api_file(session, path, name, file, fields),
    do: Api.post_file(session.host, session.token, path, name, file, fields)

  # The connected site moved to another address: go along.
  defp follow(session, moved) when is_binary(moved) and moved != session.site do
    if Config.load().site == session.site, do: Config.save(session.host, moved)
    IO.puts(:stderr, "The site is #{moved} from now on.")
  end

  defp follow(_session, _same), do: :ok

  defp show_login(url, no_browser?) do
    IO.puts(:stderr, "Log in in your browser:\n\n  #{url}\n")

    unless no_browser? || MastheadCli.CLI.open_browser(url) == :ok,
      do: IO.puts(:stderr, "Could not open a browser; open the address above.")
  end

  # By address, or else by name in any case.
  defp find_site(sites, wanted) do
    lower = String.downcase(wanted)
    named = Enum.filter(sites, &(String.downcase(&1["name"]) == lower))

    case {Enum.find(sites, &(&1["slug"] == lower)), named} do
      {%{} = site, _} ->
        {:ok, site}

      {nil, [site]} ->
        {:ok, site}

      {nil, []} ->
        {:error, "You have no site #{inspect(wanted)}: masthead sites list has yours."}

      {nil, many} ->
        {:error, "More than one is called that: #{Enum.map_join(many, ", ", & &1["slug"])}."}
    end
  end

  # ---- input ----

  defp parse(args, strict, count) do
    case OptionParser.parse(args, strict: strict, aliases: aliases(strict)) do
      {_opts, _rest, [{flag, _} | _]} ->
        {:error, {:usage, "#{flag} isn't an option here, or misses its value."}}

      {opts, rest, []} ->
        if length(rest) in count,
          do: {:ok, opts, rest},
          else: {:error, {:usage, "That takes #{describe(count)}."}}
    end
  end

  defp aliases(strict), do: if(strict[:dir], do: [d: :dir], else: [])

  defp describe(0..0), do: "no arguments"
  defp describe(1..1), do: "one argument"
  defp describe(first..last//_), do: "#{first} to #{last} arguments"

  # A bare --bump is a bugfix, as in `masthead package`.
  defp default_bump(["--bump", level | rest]) when level in ~w(major minor bugfix patch),
    do: ["--bump", level | default_bump(rest)]

  defp default_bump(["--bump" | rest]), do: ["--bump", "bugfix" | default_bump(rest)]
  defp default_bump([arg | rest]), do: [arg | default_bump(rest)]
  defp default_bump([]), do: []

  defp input(nil), do: {:ok, %{}}

  defp input("-") do
    case IO.read(:stdio, :eof) do
      text when is_binary(text) -> input(text)
      _ -> {:error, {:usage, "There is nothing on stdin."}}
    end
  end

  defp input(text) do
    case Jason.decode(text) do
      {:ok, %{} = input} -> {:ok, input}
      _ -> {:error, {:usage, ~s(The input is a JSON object, like '{"page": "about"}'.)}}
    end
  end

  defp put_body(input, nil), do: {:ok, input}

  defp put_body(input, path) do
    case File.read(path) do
      {:ok, body} -> {:ok, Map.put(input, "body", body)}
      {:error, reason} -> {:error, {:usage, "#{path}: #{:file.format_error(reason)}"}}
    end
  end

  # All of them, before any is sent.
  defp read_files(paths) do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, files} ->
      case File.read(path) do
        {:ok, content} when byte_size(content) < @max_upload_bytes ->
          {:cont, {:ok, files ++ [{Path.basename(path), content}]}}

        {:ok, _content} ->
          {:halt, {:error, "#{path} is too large: 8 MB at most."}}

        {:error, reason} ->
          {:halt, {:error, {:usage, "#{path}: #{:file.format_error(reason)}"}}}
      end
    end)
  end

  defp package(dir, bump) do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "masthead-push-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir_p!(tmp)

    try do
      with {:ok, summary} <- Packager.package(dir, tmp, bump),
           do: {:ok, File.read!(summary.path), summary}
    after
      File.rm_rf!(tmp)
    end
  end

  # ---- output ----

  defp show_tool(nil, name, _json?),
    do: {:error, "There is no tool #{name}: masthead tools lists them."}

  defp show_tool(tool, _name, true), do: json(tool)

  defp show_tool(tool, _name, _json?) do
    IO.puts("#{tool["name"]} (#{tool["kind"]})\n\n#{tool["description"]}\n\nInput:")
    json(tool["input_schema"])
  end

  defp json(value), do: IO.puts(Jason.encode!(value, pretty: true))

  defp first_sentence(text), do: text |> String.split(~r/(?<=\.)\s/, parts: 2) |> hd()

  defp table(rows, columns) do
    rows = Enum.map(rows, fn row -> row |> columns.() |> Enum.map(&to_string/1) end)

    widths =
      rows
      |> Enum.zip_with(& &1)
      |> Enum.map(fn column -> column |> Enum.map(&String.length/1) |> Enum.max() end)

    Enum.each(rows, fn row ->
      row
      |> Enum.zip_with(widths, &String.pad_trailing/2)
      |> Enum.join("  ")
      |> String.trim_trailing()
      |> IO.puts()
    end)
  end

  defp report({:usage, message}) do
    IO.puts(:stderr, message <> "\nSee masthead help.")
    2
  end

  defp report({:logged_out, host}) do
    IO.puts(:stderr, "Not logged in to #{host}: run masthead login.")
    3
  end

  defp report(:unauthorized), do: report({:logged_out, Config.load().host})

  defp report(:not_connected) do
    IO.puts(
      :stderr,
      "Not connected to a site: run masthead connect <address>, or masthead sites create <address>."
    )

    4
  end

  defp report(message) when is_binary(message) do
    IO.puts(:stderr, message)
    1
  end

  defp report(other), do: report("Something went wrong: #{inspect(other)}")
end
