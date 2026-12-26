defmodule Compos.DaemonsTest do
  @moduledoc "Daemon registry, workspace ownership, and the C-x D list."

  use Compos.Case

  alias Compos.Core.{Browser, Editor, Session}

  defp stub_browser do
    test = self()

    pid =
      spawn_link(fn ->
        receive_frames = fn receive_frames ->
          receive do
            {:browser_send, text} ->
              send(test, {:browser_frame, Jason.decode!(text)})
              receive_frames.(receive_frames)
          end
        end

        receive_frames.(receive_frames)
      end)

    Browser.attach(pid)
    on_exit(fn -> Browser.detach(pid) end)
  end

  setup do
    path = Application.fetch_env!(:compos_core, :daemon_registry_path)
    File.rm(path)
    eval!("(daemon-register-current! #f)")
    Editor.minibuffer_close()
    Editor.set_pending([])

    on_exit(fn ->
      Compos.Core.kill_buffer("*daemons*")
      Compos.Core.kill_buffer("*sessions*")
      Compos.Core.kill_buffer("*workspace-source*")
      File.rm(path)
      eval!("(daemon-register-current! #f)")
    end)

    :ok
  end

  test "C-x D opens the daemon table and RET requests same-tab navigation" do
    eval!(~s{(daemon-register! "remote" "https://dev.example.test" "server")})

    press(["C-x", "D"])

    assert Editor.current_buffer() == "*daemons*"
    assert eval!(~s{(buffer-text "*daemons*")}) =~ "remote"
    assert eval!(~s{(buffer-text "*daemons*")}) =~ "current"
    assert eval!(~s{(buffer-text "*daemons*")}) =~ "CURRENT  compos · session"
    assert eval!(~s{(buffer-local "*daemons*" 'mode-name)}) == ~s{"daemons-mode"}

    # Desktop restore re-runs the saved mode. It rebuilds the table and keys
    # from the shared registry without storing derived row text.
    eval!(~s{(set-mode! "daemons-mode")})
    assert eval!(~s{(buffer-text "*daemons*")}) =~ "remote"

    assert eval!(~s{(car (cdr (assoc "RET" (local-keys "*daemons*"))))}) ==
             ~s{"daemon-visit"}

    press("n")
    press("RET")

    assert Editor.take_navigation("f-main") ==
             "https://dev.example.test?daemon-switch=1"
  end

  test "daemon-register! refreshes an open *daemons* buffer" do
    eval!(~s{(run-command "daemons")})
    assert Editor.current_buffer() == "*daemons*"
    refute eval!(~s{(buffer-text "*daemons*")}) =~ "vidura@vidura"

    eval!(~s{(daemon-register! "vidura@vidura" "http://vidura:4004" "vidura")})

    assert eval!(~s{(buffer-text "*daemons*")}) =~ "vidura@vidura"
  end

  test "daemon-visit outside *daemons* offers a minibuffer selection and switches to the picked daemon" do
    eval!(~s{(daemon-register! "alpha" "https://alpha.example.test" "server-a")})
    eval!(~s{(daemon-register! "beta" "https://beta.example.test" "server-b")})
    eval!(~s{(begin (buffer-create "*workspace-source*") (switch-to-buffer! "*workspace-source*"))})

    assert eval!(~s{(command-applicable? "daemon-visit" "*workspace-source*")}) == "#t"

    eval!(~s{(run-command "daemon-visit")})

    mb = Editor.render_state().minibuffer
    assert mb.prompt == "Switch to daemon: "
    labels = Enum.map(mb.candidates, & &1.label)
    assert "alpha" in labels
    assert "beta" in labels
    refute "compos" in labels

    Editor.minibuffer_set_input("beta")
    press("RET")

    assert Editor.take_navigation("f-main") ==
             "https://beta.example.test?daemon-switch=1"
  end

  test "daemon-visit disambiguates daemons that share a name and reports when none exist" do
    eval!(~s{(begin (buffer-create "*workspace-source*") (switch-to-buffer! "*workspace-source*"))})

    eval!(~s{(run-command "daemon-visit")})
    assert Editor.render_state().minibuffer == nil
    assert Editor.snapshot().echo =~ "No other daemons registered"

    eval!(~s{(daemon-register! "work" "https://one.example.test" "host-1")})
    eval!(~s{(daemon-register! "work" "https://two.example.test" "host-2")})

    eval!(~s{(run-command "daemon-visit")})

    mb = Editor.render_state().minibuffer
    labels = Enum.map(mb.candidates, & &1.label)
    assert "work (https://one.example.test)" in labels
    assert "work (https://two.example.test)" in labels

    Editor.minibuffer_set_input("work (https://two.example.test)")
    press("RET")

    assert Editor.take_navigation("f-main") ==
             "https://two.example.test?daemon-switch=1"
  end

  test "a stopped worktree daemon starts before the tab switches" do
    workspace =
      Path.join(System.tmp_dir!(), "daemon-switch-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(workspace, "apps/compos_core"))
    File.write!(Path.join(workspace, "mix.exs"), "# test checkout\n")
    test = self()

    Application.put_env(:compos_core, :workspace_daemon_provisioner, fn path, name ->
      send(test, {:daemon_started, path, name})
      {:ok, %{url: "http://localhost:4212", home: "/tmp/a1-home", port: 4212}}
    end)

    on_exit(fn ->
      Application.delete_env(:compos_core, :workspace_daemon_provisioner)
      File.rm_rf!(workspace)
    end)

    eval!(
      ~s{(daemon-assign-workspace! "worktree-a1" "http://localhost:4204" "/tmp/a1-home" "#{workspace}")}
    )

    press(["C-x", "D"])
    press("n")
    press("RET")

    assert_receive {:daemon_started, ^workspace, "a1"}

    assert Editor.take_navigation("f-main") ==
             "http://localhost:4212?daemon-switch=1"
  end

  test "a worktree switch stays put when its daemon cannot start" do
    workspace =
      Path.join(System.tmp_dir!(), "daemon-failed-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(workspace, "apps/compos_core"))
    File.write!(Path.join(workspace, "mix.exs"), "# test checkout\n")

    Application.put_env(:compos_core, :workspace_daemon_provisioner, fn _path, _name ->
      {:error, :boot_failed}
    end)

    on_exit(fn ->
      Application.delete_env(:compos_core, :workspace_daemon_provisioner)
      File.rm_rf!(workspace)
    end)

    eval!(
      ~s{(daemon-assign-workspace! "worktree-broken" "http://localhost:4298" "/tmp/broken-home" "#{workspace}")}
    )

    press(["C-x", "D"])
    press("n")
    press("RET")

    assert Editor.take_navigation("f-main") == nil
    assert Editor.snapshot().echo =~ "workspace daemon failed"
  end

  test "one workspace cannot belong to two registered daemons" do
    workspace = "/tmp/daemon-owned-#{System.unique_integer([:positive])}"
    daemon_url = eval!("(editor-url)") |> String.trim("\"")
    assert eval!(~s{(daemon-claim-workspace! "#{workspace}")}) =~ daemon_url

    current = eval!(~s{(daemon-workspace-owner "#{workspace}")})
    assert current =~ ~s{name "compos"}

    path = Application.fetch_env!(:compos_core, :daemon_registry_path)

    entries = Jason.decode!(File.read!(path))

    remote = %{
      "name" => "remote",
      "url" => "https://remote.example.test",
      "location" => "server",
      "workspace" => workspace,
      "workspaces" => [workspace]
    }

    current =
      Enum.map(entries, fn entry ->
        if entry["url"] == daemon_url,
          do: Map.put(entry, "workspaces", []),
          else: entry
      end)

    File.write!(path, Jason.encode!([remote | current]))

    assert {:error, error} = Session.eval(~s{(daemon-claim-workspace! "#{workspace}")})
    assert error =~ "this session belongs to another daemon"
  end

  test "a workspace can be assigned to its provisioned daemon" do
    workspace = "/tmp/daemon-feature-#{System.unique_integer([:positive])}"

    eval!(
      ~s{(daemon-assign-workspace! "worktree-a1" "http://localhost:4204" "/tmp/a1-home" "#{workspace}")}
    )

    owner = eval!(~s{(daemon-workspace-owner "#{workspace}")})
    assert owner =~ ~s{name "worktree-a1"}
    assert owner =~ ~s{url "http://localhost:4204"}
    assert owner =~ workspace
  end

  @tag skip: "Not yet sorted: Scheme behavior or a real failure. Check, then fix or port to the matching Scheme suite"
  test "M-x sessions lists daemon sessions and RET opens the selected daemon in a new tab" do
    stub_browser()
    workspace = "/tmp/workspace-tab-#{System.unique_integer([:positive])}"

    eval!(
      ~s{(daemon-assign-workspace! "worktree-tab" "http://localhost:4208" "/tmp/tab-home" "#{workspace}")}
    )

    eval!(~s{(daemon-name-workspace! "#{workspace}" "compos" "workspace prompts")})

    eval!(
      ~s{(begin (buffer-create "*workspace-source*") (switch-to-buffer! "*workspace-source*"))}
    )

    eval!(~s{(run-command "sessions")})

    assert Editor.current_buffer() == "*sessions*"
    assert eval!(~s{(buffer-text "*sessions*")}) =~ "compos"
    assert eval!(~s{(buffer-text "*sessions*")}) =~ "workspace prompts"
    assert eval!(~s{(buffer-text "*sessions*")}) =~ workspace
    assert eval!(~s{(buffer-local "*sessions*" 'mode-name)}) == ~s{"sessions-mode"}

    eval!(~s{(list-goto-first-entry "*sessions*")})
    press("RET")

    assert_receive {:browser_frame, %{"op" => "open", "url" => "http://localhost:4208"}}
  end

  @tag skip: "Not yet sorted: Scheme behavior or a real failure. Check, then fix or port to the matching Scheme suite"
  test "M-x sessions starts a stopped worktree daemon before opening its tab" do
    stub_browser()

    workspace =
      Path.join(System.tmp_dir!(), "workspace-start-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(workspace, "apps/compos_core"))
    File.write!(Path.join(workspace, "mix.exs"), "# test checkout\n")
    test = self()

    Application.put_env(:compos_core, :workspace_daemon_provisioner, fn path, name ->
      send(test, {:daemon_started, path, name})
      {:ok, %{url: "http://localhost:4214", home: "/tmp/a2-home", port: 4214}}
    end)

    on_exit(fn ->
      Application.delete_env(:compos_core, :workspace_daemon_provisioner)
      File.rm_rf!(workspace)
    end)

    eval!(
      ~s{(daemon-assign-workspace! "worktree-a2" "http://localhost:4208" "/tmp/a2-home" "#{workspace}")}
    )

    eval!(~s{(run-command "sessions")})
    eval!(~s{(list-goto-first-entry "*sessions*")})
    press("RET")

    assert_receive {:daemon_started, ^workspace, "a2"}
    assert_receive {:browser_frame, %{"op" => "open", "url" => "http://localhost:4214"}}
  end
end
