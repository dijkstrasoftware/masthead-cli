defmodule MastheadCli.RemoteTest do
  # Not async: the config is where the environment says.
  use ExUnit.Case

  import Bitwise
  import ExUnit.CaptureIO

  alias MastheadCli.{FakeMasthead, FixtureTheme, Remote}
  alias MastheadCli.Remote.{Config, Login}

  @vars ~w(XDG_CONFIG_HOME MASTHEAD_HOST MASTHEAD_TOKEN MASTHEAD_SITE)

  setup do
    before = Map.new(@vars, &{&1, System.get_env(&1)})
    dir = Path.join(System.tmp_dir!(), "mh_remote_#{System.unique_integer([:positive])}")
    Enum.each(@vars, &System.delete_env/1)
    System.put_env("XDG_CONFIG_HOME", dir)

    on_exit(fn ->
      File.rm_rf!(dir)
      System.put_env(before)
    end)

    %{dir: dir}
  end

  defp logged_in(answers, site \\ "bakery") do
    host = FakeMasthead.start!(answers)
    Config.save(host, site)
    Config.save_token(host, "mhc_secret")
    host
  end

  # {exit code, stdout, stderr}
  defp run(argv, stdin \\ "") do
    test = self()

    err =
      capture_io(:stderr, fn ->
        out = capture_io(stdin, fn -> send(test, {:code, Remote.run(argv)}) end)
        send(test, {:out, out})
      end)

    assert_received {:code, code}
    assert_received {:out, out}
    {code, out, err}
  end

  describe "config" do
    test "the token is only the user's to read", %{dir: dir} do
      Config.save_token("https://a", "mhc_a")
      Config.save_token("https://b", "mhc_b")
      assert (File.stat!(Path.join(dir, "masthead/credentials.json")).mode &&& 0o777) == 0o600
      assert (File.stat!(Path.join(dir, "masthead")).mode &&& 0o777) == 0o700

      Config.delete_token("https://a")
      assert {nil, "mhc_b"} = {Config.token("https://a"), Config.token("https://b")}
    end

    test "the environment goes first, and a site stays with its host" do
      Config.save("localhost:4000/", "bakery")
      assert Config.load() == %{host: "http://localhost:4000", site: "bakery"}

      System.put_env("MASTHEAD_SITE", "other")
      System.put_env("MASTHEAD_TOKEN", "mhc_env")
      assert Config.load().site == "other"
      assert Config.token("anything") == "mhc_env"

      System.delete_env("MASTHEAD_SITE")
      System.put_env("MASTHEAD_HOST", "example.com")
      assert Config.load() == %{host: "https://example.com", site: nil}
    end
  end

  describe "login" do
    defp login(host, browser),
      do: Login.run(host, fn url -> spawn(fn -> browser.(url) end) end, 2000)

    defp back(url, answer) do
      query = URI.decode_query(URI.parse(url).query)
      visit(query["port"], Map.merge(%{state: query["state"]}, answer))
    end

    defp visit(port, params) do
      url = ~c"http://127.0.0.1:#{port}/callback?#{URI.encode_query(params)}"
      {:ok, {{_, status, _}, _, _}} = :httpc.request(url)
      status
    end

    test "trades the code, with the verifier the browser never saw" do
      host =
        FakeMasthead.start!(%{{"POST", "/login"} => {200, %{token: "mhc_x", email: "a@b.c"}}})

      test = self()

      assert {:ok, %{"token" => "mhc_x"}} =
               login(host, fn url ->
                 send(test, {:url, url})
                 back(url, %{code: "the-code"})
               end)

      assert_received {:url, url}
      assert String.starts_with?(url, host <> "/cli/authorize?")
      challenge = URI.decode_query(URI.parse(url).query)["code_challenge"]

      assert_received {:request, "POST", "/login", [],
                       %{"code" => "the-code", "verifier" => verifier}}

      assert Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false) == challenge
      refute url =~ verifier
    end

    test "opens a browser, unless told not to or there is none", %{dir: dir} do
      host =
        FakeMasthead.start!(%{{"POST", "/login"} => {200, %{token: "mhc_x", email: "a@b.c"}}})

      System.put_env("MASTHEAD_HOST", host)
      opened = Path.join(dir, "opened")
      File.mkdir_p!(dir)
      path = System.get_env("PATH")
      on_exit(fn -> System.put_env("PATH", path) end)

      # Stands in for the browser too: the address is the opener's to visit.
      opener = fn exit ->
        for name <- ~w(open xdg-open) do
          file = Path.join(dir, name)

          File.write!(
            file,
            "#!/bin/sh\necho \"$1\" > #{opened}.tmp\nmv #{opened}.tmp #{opened}\nexit #{exit}\n"
          )

          File.chmod!(file, 0o755)
        end
      end

      visitor = fn -> spawn(fn -> back(wait_for(opened), %{code: "c"}) end) end

      System.put_env("PATH", dir <> ":/bin:/usr/bin")
      opener.(0)
      visitor.()
      assert {0, out, err} = run(["login"])
      assert out =~ "Logged in to #{host} as a@b.c"
      refute err =~ "Could not open"
      assert Config.token(host) == "mhc_x"

      File.rm!(opened)
      opener.(1)
      visitor.()
      assert {0, _, err} = run(["login"])
      assert err =~ "Could not open a browser"
    end

    defp wait_for(file) do
      case File.read(file) do
        {:ok, url} ->
          String.trim(url)

        _ ->
          Process.sleep(20)
          wait_for(file)
      end
    end

    test "a request without the state doesn't end it; the person's cancel does" do
      test = self()

      assert {:error, "The login was cancelled" <> _} =
               login("http://127.0.0.1:1", fn url ->
                 port = URI.decode_query(URI.parse(url).query)["port"]
                 send(test, {:forged, visit(port, %{code: "evil", state: "guess"})})
                 back(url, %{error: "access_denied"})
               end)

      assert_received {:forged, 400}
    end
  end

  describe "exit codes" do
    test "2 for bad usage, before anything is sent" do
      logged_in(%{})

      for argv <- [
            ["call"],
            ["call", "get_page", "[1]"],
            ["call", "get_page", "{", "x"],
            ["call", "create_page", "{}", "--body-file", "/nope"],
            ["sites", "--nope"],
            ["connect"],
            ["theme"],
            ["theme", "push", "here"],
            ["upload", "/nope.png"],
            ["instructions", "--site", "a/../b"]
          ] do
        assert {2, "", err} = run(argv)
        assert err =~ "masthead help"
      end

      refute_received {:request, _, _, _, _}
    end

    test "3 when not logged in, or not anymore" do
      assert {3, _, "Not logged in to https://masthead.site" <> _} = run(["whoami"])
      logged_in(%{{"GET", "/me"} => {401, %{error: "x"}}})
      assert {3, _, err} = run(["status"])
      assert err =~ "masthead login"
    end

    test "4 without a site; --site and MASTHEAD_SITE give one" do
      path = "/sites/bakery/call"
      logged_in(%{{"POST", path} => {200, %{result: [], site: "bakery"}}}, nil)
      assert {4, "", err} = run(["call", "list_tags"])
      assert err =~ "masthead sites create"

      assert {0, "[]\n", ""} = run(["call", "list_tags", "--site", "bakery"])
      System.put_env("MASTHEAD_SITE", "bakery")
      assert {0, "[]\n", ""} = run(["call", "list_tags"])
      # Neither changes what the CLI is connected to.
      System.delete_env("MASTHEAD_SITE")
      assert Config.load().site == nil
    end

    test "1 with Masthead's reason, and when it isn't there" do
      logged_in(%{{"POST", "/sites/bakery/call"} => {422, %{error: "title is required"}}})
      assert {1, "", "title is required\n"} = run(["call", "create_page"])

      System.put_env("MASTHEAD_HOST", "http://127.0.0.1:1")
      System.put_env("MASTHEAD_TOKEN", "mhc_x")
      assert {1, "", err} = run(["sites"])
      assert err =~ "nothing is listening"
    end
  end

  test "making a site connects to it" do
    site = %{slug: "bakery", name: "The Bakery", url: "https://bakery.masthead.site"}
    host = logged_in(%{{"POST", "/sites"} => {201, site}}, nil)
    assert {0, out, ""} = run(["sites", "create", "bakery", "--name", "The Bakery"])
    assert out =~ "https://bakery.masthead.site"
    assert Config.load() == %{host: host, site: "bakery"}

    assert_received {:request, "POST", "/sites", ["Bearer mhc_secret"], body}
    assert body == %{"slug" => "bakery", "name" => "The Bakery"}
  end

  test "connects by address or name, and says when it can't" do
    sites = [
      %{slug: "a", name: "Shop", url: "u", online: true},
      %{slug: "b", name: "Blog", url: "u", online: false},
      %{slug: "c", name: "blog", url: "u", online: true}
    ]

    logged_in(%{{"GET", "/sites"} => {200, sites}})
    assert {0, _, _} = run(["connect", "shop"])
    assert Config.load().site == "a"
    assert {0, _, _} = run(["connect", "c"])
    assert Config.load().site == "c"
    assert {1, _, err} = run(["connect", "Blog"])
    assert err =~ "b, c"
    assert {1, _, _} = run(["connect", "nope"])
    assert Config.load().site == "c"

    assert {0, out, _} = run(["sites", "list"])
    assert out =~ ~r/b +Blog +u +offline/
  end

  test "call takes its input from the argument, stdin and a body file", %{dir: dir} do
    logged_in(%{{"POST", "/sites/bakery/call"} => {200, %{result: %{ok: true}, site: "bakery"}}})
    body = Path.join(dir, "about.md")
    File.write!(body, "It's \"quoted\"\n")

    assert {0, out, ""} =
             run(["call", "create_page", "-", "--body-file", body], ~s({"title":"é"}))

    assert Jason.decode!(out) == %{"ok" => true}

    assert_received {:request, _, _, _, sent}
    assert sent["input"] == %{"title" => "é", "body" => "It's \"quoted\"\n"}
  end

  test "follows the site to a new address" do
    logged_in(%{{"POST", "/sites/bakery/call"} => {200, %{result: %{}, site: "baker"}}})
    assert {0, _, err} = run(["call", "change_address", ~s({"slug":"baker"})])
    assert err =~ "baker"
    assert Config.load().site == "baker"
  end

  test "theme push sends the packaged theme, and leaves no zip" do
    answer = %{result: %{name: "Test Theme", version: "1.0.1", in_use: true}}

    logged_in(%{
      {"POST", "/sites/bakery/theme"} => {200, answer},
      {"POST", "/sites/bakery/call"} => {200, %{result: [], site: "bakery"}}
    })

    dir = FixtureTheme.create!(%{"assets/app.js" => "1"})
    on_exit(fn -> File.rm_rf!(dir) end)

    assert {0, out, err} = run(["theme", "push", "--dir", dir, "--bump"])
    assert Jason.decode!(out)["in_use"]
    assert err =~ "Test Theme 1.0.1 is on bakery"
    assert File.read!(Path.join(dir, "manifest.json")) =~ ~s("version": "1.0.1")

    assert_received {:request, _, _, _, %{"activate" => "true", "theme" => {name, zip}}}
    assert name == "test-theme-1.0.1.zip"
    {:ok, files} = :zip.unzip(zip, [:memory])
    assert List.keymember?(files, ~c"assets/app.js", 0)
    assert Path.wildcard(Path.join(System.tmp_dir!(), "masthead-push-*")) == []

    assert {0, _, _} = run(["theme", "push", "--dir", dir, "--no-activate"])
    assert_received {:request, _, _, _, %{"activate" => "false"}}
  end

  describe "themes" do
    defp themed(mine, installed \\ []) do
      logged_in(%{
        {"POST", "/sites/bakery/call"} => fn
          %{"input" => %{"from" => "mine"}} -> %{result: mine}
          %{"input" => %{"from" => "installed"}} -> %{result: installed}
          %{"tool" => "use_theme"} -> %{result: %{name: "Rye", version: "1.0.0"}}
        end,
        {"POST", "/sites/bakery/theme"} =>
          {200, %{result: %{name: "Test Theme", version: "1.0.1", in_use: true}}}
      })
    end

    defp used(sites, others),
      do: [%{id: 1, slug: "test-theme", used_by: %{sites: sites, others: others}}]

    test "a push that changes other sites stops before it touches anything" do
      dir = FixtureTheme.create!()
      on_exit(fn -> File.rm_rf!(dir) end)
      push = ["theme", "push", "--dir", dir, "--bump"]
      themed(used(["bakery", "cafe"], 2))

      assert {1, "", err} = run(push)
      assert err =~ "cafe, 2 of other people"
      refute err =~ "bakery"
      assert File.read!(Path.join(dir, "manifest.json")) =~ ~s("version": "1.0.0")
      refute_received {:request, "POST", "/sites/bakery/theme", _, _}

      assert {0, _, _} = run(push ++ ["--yes"])
      assert_received {:request, "POST", "/sites/bakery/theme", _, _}
    end

    test "a push that only changes this site goes ahead" do
      dir = FixtureTheme.create!()
      on_exit(fn -> File.rm_rf!(dir) end)

      for mine <- [[], used(["bakery"], 0)] do
        stop_supervised(Bandit)
        themed(mine)
        assert {0, _, _} = run(["theme", "push", "--dir", dir])
      end
    end

    test "lists yours and the site's once, and uses one by name" do
      rye = %{id: 2, slug: "rye", name: "Rye", version: "1.0.0", in_use: true}
      default = %{id: 1, slug: "default", name: "Default", version: "1.9.0", in_use: false}
      themed([rye], [default, rye])

      assert {0, out, _} = run(["theme", "list"])
      assert out == "rye      Rye      1.0.0  2  in use, yours\ndefault  Default  1.9.0  1\n"

      assert {0, _, "Rye 1.0.0 is on bakery.\n"} = run(["theme", "use", "rye"])

      assert_received {:request, _, _, _,
                       %{"tool" => "use_theme", "input" => %{"theme" => "rye"}}}
    end

    defp zipped(files) do
      files = for {name, body} <- files, do: {String.to_charlist(name), body}
      {:ok, {_, zip}} = :zip.create(~c"t.zip", files, [:memory])
      logged_in(%{{"GET", "/sites/bakery/theme"} => {200, zip}})
    end

    test "pull writes a new directory, never over what is there", %{dir: dir} do
      manifest = ~s({"name": "Rye", "slug": "rye", "version": "1.0.0"})
      zipped(%{"manifest.json" => manifest, "assets/a/b.woff2" => <<0, 255>>})
      target = Path.join(dir, "rye")

      assert {0, out, _} = run(["theme", "pull", "rye", "--dir", target])
      assert out =~ "Rye 1.0.0 is in #{target}"
      assert File.read!(Path.join(target, "assets/a/b.woff2")) == <<0, 255>>

      File.write!(Path.join(target, "manifest.json"), "mine")
      assert {1, _, err} = run(["theme", "pull", "--dir", target])
      assert err =~ "isn't empty"
      assert File.read!(Path.join(target, "manifest.json")) == "mine"
    end

    test "pull writes nothing outside its directory", %{dir: dir} do
      target = Path.join(dir, "rye")

      for files <- [
            %{"manifest.json" => ~s({"slug": "../rye"})},
            %{"theme.css" => ""}
          ] do
        stop_supervised(Bandit)
        zipped(files)
        assert {1, _, err} = run(["theme", "pull", "--dir", target])
        assert err =~ "isn't a theme"
        refute File.exists?(target)
      end

      # Erlang leaves such a file out by itself, and says so.
      stop_supervised(Bandit)
      zipped(%{"manifest.json" => ~s({"slug": "rye"}), "../out.txt" => "x"})
      ExUnit.CaptureLog.capture_log(fn -> run(["theme", "pull", "--dir", target]) end)
      refute File.exists?(Path.join(dir, "out.txt"))
    end
  end

  test "upload sends bytes as they are, and shows what got there", %{dir: dir} do
    File.mkdir_p!(dir)
    logged_in(%{{"POST", "/sites/bakery/uploads"} => {201, %{result: %{id: 7}}}})
    png = Path.join(dir, "a.png")
    File.write!(png, <<0, 255, 13, 10, 45, 45>>)

    assert {0, out, _} = run(["upload", png, png])
    assert [%{"id" => 7}, %{"id" => 7}] = Jason.decode!(out)
    assert_received {:request, _, _, _, %{"file" => {"a.png", <<0, 255, 13, 10, 45, 45>>}}}
  end

  test "tools lists, and shows one's input" do
    schema = %{type: "object", properties: %{page: %{type: "string"}}}
    tool = %{name: "get_page", kind: "read", description: "One page. More.", input_schema: schema}
    logged_in(%{{"GET", "/tools"} => {200, [tool]}})
    assert {0, "get_page  read  One page.\n", _} = run(["tools"])
    assert {0, out, _} = run(["tools", "get_page"])
    assert out =~ ~s("properties")
    assert {1, _, _} = run(["tools", "nope"])
  end

  test "logout forgets the token, also when Masthead already had" do
    host = logged_in(%{{"DELETE", "/session"} => {401, %{}}})
    assert {0, _, _} = run(["logout"])
    assert Config.token(host) == nil
  end
end
