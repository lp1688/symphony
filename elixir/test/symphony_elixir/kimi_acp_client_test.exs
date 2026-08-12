defmodule SymphonyElixir.KimiAcpClientTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Kimi.AcpClient

  test "kimi acp client runs a turn and streams session updates" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-kimi-acp-turn-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")
      workspace = Path.join(workspace_root, "MT-K1")
      kimi_binary = Path.join(test_root, "fake-kimi")
      trace_file = Path.join(test_root, "kimi-acp.trace")
      previous_trace = System.get_env("SYMP_TEST_KIMI_TRACE")

      on_exit(fn ->
        restore_env("SYMP_TEST_KIMI_TRACE", previous_trace)
      end)

      System.put_env("SYMP_TEST_KIMI_TRACE", trace_file)
      File.mkdir_p!(workspace)

      File.write!(kimi_binary, """
      #!/bin/sh
      trace_file="${SYMP_TEST_KIMI_TRACE:-/tmp/kimi-acp.trace}"
      count=0
      while IFS= read -r line; do
        count=$((count + 1))
        printf 'JSON:%s\\n' "$line" >> "$trace_file"

        case "$count" in
          1)
            printf '%s\\n' '{"id":1,"result":{"protocolVersion":1,"agentCapabilities":{},"authMethods":[]}}'
            ;;
          2)
            printf '%s\\n' '{"id":2,"result":{"sessionId":"sess-k1"}}'
            ;;
          3)
            printf '%s\\n' '{"id":3,"result":{"configOptions":[]}}'
            ;;
          4)
            printf '%s\\n' '{"method":"session/update","params":{"sessionId":"sess-k1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"OK"}}}}'
            printf '%s\\n' '{"id":4,"result":{"stopReason":"end_turn"}}'
            ;;
          *)
            exit 0
            ;;
        esac
      done
      """)

      File.chmod!(kimi_binary, 0o755)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        agent_kind: "kimi",
        kimi_command: "#{kimi_binary} acp"
      )

      issue = %Issue{
        id: "issue-kimi-turn",
        identifier: "MT-K1",
        title: "Run a kimi turn",
        description: "Ensure the ACP client completes a turn",
        state: "In Progress",
        url: "https://example.org/issues/MT-K1",
        labels: ["backend"]
      }

      test_pid = self()

      assert {:ok, result} =
               AcpClient.run(workspace, "Reply with OK", issue, on_message: fn message -> send(test_pid, {:kimi_message, message}) end)

      assert result[:result]["stopReason"] == "end_turn"
      assert is_binary(result[:session_id])
      assert result[:thread_id] == "sess-k1"

      assert_received {:kimi_message, %{event: :session_started, session_id: _session_id}}

      assert_received {:kimi_message,
                       %{
                         event: :notification,
                         payload: %{"method" => "session/update"}
                       }}

      assert_received {:kimi_message, %{event: :turn_completed}}

      trace = File.read!(trace_file)
      lines = String.split(trace, "\n", trim: true)

      assert Enum.any?(lines, fn line ->
               payload = trace_payload(line)

               payload["method"] == "session/new" and
                 get_in(payload, ["params", "cwd"]) == workspace and
                 get_in(payload, ["params", "mcpServers"]) == []
             end)

      assert Enum.any?(lines, fn line ->
               payload = trace_payload(line)

               payload["method"] == "session/set_config_option" and
                 get_in(payload, ["params", "configId"]) == "mode" and
                 get_in(payload, ["params", "value"]) == "auto"
             end)

      assert Enum.any?(lines, fn line ->
               payload = trace_payload(line)

               payload["method"] == "session/prompt" and
                 get_in(payload, ["params", "prompt"]) == [
                   %{"type" => "text", "text" => "Reply with OK"}
                 ]
             end)
    after
      File.rm_rf(test_root)
    end
  end

  test "kimi acp client auto-approves permission requests in auto mode" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-kimi-acp-approve-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")
      workspace = Path.join(workspace_root, "MT-K2")
      kimi_binary = Path.join(test_root, "fake-kimi")
      trace_file = Path.join(test_root, "kimi-acp-approve.trace")
      previous_trace = System.get_env("SYMP_TEST_KIMI_TRACE")

      on_exit(fn ->
        restore_env("SYMP_TEST_KIMI_TRACE", previous_trace)
      end)

      System.put_env("SYMP_TEST_KIMI_TRACE", trace_file)
      File.mkdir_p!(workspace)

      File.write!(kimi_binary, """
      #!/bin/sh
      trace_file="${SYMP_TEST_KIMI_TRACE:-/tmp/kimi-acp-approve.trace}"
      count=0
      while IFS= read -r line; do
        count=$((count + 1))
        printf 'JSON:%s\\n' "$line" >> "$trace_file"

        case "$count" in
          1)
            printf '%s\\n' '{"id":1,"result":{"protocolVersion":1}}'
            ;;
          2)
            printf '%s\\n' '{"id":2,"result":{"sessionId":"sess-k2"}}'
            ;;
          3)
            printf '%s\\n' '{"id":3,"result":{"configOptions":[]}}'
            ;;
          4)
            printf '%s\\n' '{"id":99,"method":"session/request_permission","params":{"sessionId":"sess-k2","options":[{"optionId":"allow-once","name":"Allow once","kind":"allow_once"},{"optionId":"reject-once","name":"Reject once","kind":"reject_once"}]}}'
            ;;
          5)
            printf '%s\\n' '{"id":4,"result":{"stopReason":"end_turn"}}'
            ;;
          *)
            exit 0
            ;;
        esac
      done
      """)

      File.chmod!(kimi_binary, 0o755)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        agent_kind: "kimi",
        kimi_command: "#{kimi_binary} acp",
        kimi_mode: "auto"
      )

      issue = %Issue{
        id: "issue-kimi-approve",
        identifier: "MT-K2",
        title: "Auto approve permission",
        description: "Ensure permission requests are auto approved in auto mode",
        state: "In Progress",
        url: "https://example.org/issues/MT-K2",
        labels: ["backend"]
      }

      assert {:ok, _result} = AcpClient.run(workspace, "Do something", issue)

      trace = File.read!(trace_file)
      lines = String.split(trace, "\n", trim: true)

      assert Enum.any?(lines, fn line ->
               payload = trace_payload(line)

               payload["id"] == 99 and
                 get_in(payload, ["result", "outcome"]) == %{
                   "outcome" => "selected",
                   "optionId" => "allow-once"
                 }
             end)
    after
      File.rm_rf(test_root)
    end
  end

  test "kimi acp client denies permission requests in default mode" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-kimi-acp-deny-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")
      workspace = Path.join(workspace_root, "MT-K3")
      kimi_binary = Path.join(test_root, "fake-kimi")
      trace_file = Path.join(test_root, "kimi-acp-deny.trace")
      previous_trace = System.get_env("SYMP_TEST_KIMI_TRACE")

      on_exit(fn ->
        restore_env("SYMP_TEST_KIMI_TRACE", previous_trace)
      end)

      System.put_env("SYMP_TEST_KIMI_TRACE", trace_file)
      File.mkdir_p!(workspace)

      File.write!(kimi_binary, """
      #!/bin/sh
      trace_file="${SYMP_TEST_KIMI_TRACE:-/tmp/kimi-acp-deny.trace}"
      count=0
      while IFS= read -r line; do
        count=$((count + 1))
        printf 'JSON:%s\\n' "$line" >> "$trace_file"

        case "$count" in
          1)
            printf '%s\\n' '{"id":1,"result":{"protocolVersion":1}}'
            ;;
          2)
            printf '%s\\n' '{"id":2,"result":{"sessionId":"sess-k3"}}'
            ;;
          3)
            printf '%s\\n' '{"id":3,"result":{"configOptions":[]}}'
            ;;
          4)
            printf '%s\\n' '{"id":98,"method":"session/request_permission","params":{"sessionId":"sess-k3","options":[{"optionId":"allow-once","name":"Allow once","kind":"allow_once"},{"optionId":"reject-once","name":"Reject once","kind":"reject_once"}]}}'
            ;;
          5)
            printf '%s\\n' '{"id":4,"result":{"stopReason":"end_turn"}}'
            ;;
          *)
            exit 0
            ;;
        esac
      done
      """)

      File.chmod!(kimi_binary, 0o755)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        agent_kind: "kimi",
        kimi_command: "#{kimi_binary} acp",
        kimi_mode: "default"
      )

      issue = %Issue{
        id: "issue-kimi-deny",
        identifier: "MT-K3",
        title: "Deny permission",
        description: "Ensure permission requests are denied outside auto modes",
        state: "In Progress",
        url: "https://example.org/issues/MT-K3",
        labels: ["backend"]
      }

      assert {:ok, _result} = AcpClient.run(workspace, "Do something", issue)

      trace = File.read!(trace_file)
      lines = String.split(trace, "\n", trim: true)

      assert Enum.any?(lines, fn line ->
               payload = trace_payload(line)

               payload["id"] == 98 and
                 get_in(payload, ["result", "outcome"]) == %{
                   "outcome" => "selected",
                   "optionId" => "reject-once"
                 }
             end)
    after
      File.rm_rf(test_root)
    end
  end

  test "kimi acp client serves fs read and write requests from the workspace" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-kimi-acp-fs-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")
      workspace = Path.join(workspace_root, "MT-K4")
      kimi_binary = Path.join(test_root, "fake-kimi")
      trace_file = Path.join(test_root, "kimi-acp-fs.trace")
      previous_trace = System.get_env("SYMP_TEST_KIMI_TRACE")

      on_exit(fn ->
        restore_env("SYMP_TEST_KIMI_TRACE", previous_trace)
      end)

      System.put_env("SYMP_TEST_KIMI_TRACE", trace_file)
      File.mkdir_p!(workspace)
      File.write!(Path.join(workspace, "note.txt"), "hello kimi")

      File.write!(kimi_binary, """
      #!/bin/sh
      trace_file="${SYMP_TEST_KIMI_TRACE:-/tmp/kimi-acp-fs.trace}"
      count=0
      while IFS= read -r line; do
        count=$((count + 1))
        printf 'JSON:%s\\n' "$line" >> "$trace_file"

        case "$count" in
          1)
            printf '%s\\n' '{"id":1,"result":{"protocolVersion":1}}'
            ;;
          2)
            printf '%s\\n' '{"id":2,"result":{"sessionId":"sess-k4"}}'
            ;;
          3)
            printf '%s\\n' '{"id":3,"result":{"configOptions":[]}}'
            ;;
          4)
            printf '%s\\n' '{"id":97,"method":"fs/read_text_file","params":{"sessionId":"sess-k4","path":"note.txt"}}'
            ;;
          5)
            printf '%s\\n' '{"id":96,"method":"fs/write_text_file","params":{"sessionId":"sess-k4","path":"out/result.txt","content":"written by agent"}}'
            ;;
          6)
            printf '%s\\n' '{"id":4,"result":{"stopReason":"end_turn"}}'
            ;;
          *)
            exit 0
            ;;
        esac
      done
      """)

      File.chmod!(kimi_binary, 0o755)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        agent_kind: "kimi",
        kimi_command: "#{kimi_binary} acp"
      )

      issue = %Issue{
        id: "issue-kimi-fs",
        identifier: "MT-K4",
        title: "Serve fs requests",
        description: "Ensure fs reverse RPCs are served from the workspace",
        state: "In Progress",
        url: "https://example.org/issues/MT-K4",
        labels: ["backend"]
      }

      assert {:ok, _result} = AcpClient.run(workspace, "Read and write files", issue)

      assert File.read!(Path.join(workspace, "out/result.txt")) == "written by agent"

      trace = File.read!(trace_file)
      lines = String.split(trace, "\n", trim: true)

      assert Enum.any?(lines, fn line ->
               payload = trace_payload(line)

               payload["id"] == 97 and
                 get_in(payload, ["result", "content"]) == "hello kimi"
             end)

      assert Enum.any?(lines, fn line ->
               payload = trace_payload(line)

               payload["id"] == 96 and payload["result"] == %{}
             end)
    after
      File.rm_rf(test_root)
    end
  end

  test "kimi acp client falls back to session/set_mode when set_config_option fails" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-kimi-acp-set-mode-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")
      workspace = Path.join(workspace_root, "MT-K5")
      kimi_binary = Path.join(test_root, "fake-kimi")
      trace_file = Path.join(test_root, "kimi-acp-set-mode.trace")
      previous_trace = System.get_env("SYMP_TEST_KIMI_TRACE")

      on_exit(fn ->
        restore_env("SYMP_TEST_KIMI_TRACE", previous_trace)
      end)

      System.put_env("SYMP_TEST_KIMI_TRACE", trace_file)
      File.mkdir_p!(workspace)

      File.write!(kimi_binary, """
      #!/bin/sh
      trace_file="${SYMP_TEST_KIMI_TRACE:-/tmp/kimi-acp-set-mode.trace}"
      count=0
      while IFS= read -r line; do
        count=$((count + 1))
        printf 'JSON:%s\\n' "$line" >> "$trace_file"

        case "$count" in
          1)
            printf '%s\\n' '{"id":1,"result":{"protocolVersion":1}}'
            ;;
          2)
            printf '%s\\n' '{"id":2,"result":{"sessionId":"sess-k5"}}'
            ;;
          3)
            printf '%s\\n' '{"id":3,"error":{"code":-32601,"message":"unknown config option"}}'
            ;;
          4)
            printf '%s\\n' '{"id":3,"result":{}}'
            ;;
          5)
            printf '%s\\n' '{"id":4,"result":{"stopReason":"end_turn"}}'
            ;;
          *)
            exit 0
            ;;
        esac
      done
      """)

      File.chmod!(kimi_binary, 0o755)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        agent_kind: "kimi",
        kimi_command: "#{kimi_binary} acp"
      )

      issue = %Issue{
        id: "issue-kimi-set-mode",
        identifier: "MT-K5",
        title: "Fallback to set_mode",
        description: "Ensure set_mode fallback configures the permission mode",
        state: "In Progress",
        url: "https://example.org/issues/MT-K5",
        labels: ["backend"]
      }

      assert {:ok, _result} = AcpClient.run(workspace, "Reply with OK", issue)

      trace = File.read!(trace_file)
      lines = String.split(trace, "\n", trim: true)

      assert Enum.any?(lines, fn line ->
               payload = trace_payload(line)

               payload["method"] == "session/set_mode" and
                 get_in(payload, ["params", "modeId"]) == "auto"
             end)
    after
      File.rm_rf(test_root)
    end
  end

  test "kimi acp client sends session/cancel on stop_session" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-kimi-acp-cancel-#{System.unique_integer([:positive])}"
      )

    try do
      workspace_root = Path.join(test_root, "workspaces")
      workspace = Path.join(workspace_root, "MT-K6")
      kimi_binary = Path.join(test_root, "fake-kimi")
      trace_file = Path.join(test_root, "kimi-acp-cancel.trace")
      previous_trace = System.get_env("SYMP_TEST_KIMI_TRACE")

      on_exit(fn ->
        restore_env("SYMP_TEST_KIMI_TRACE", previous_trace)
      end)

      System.put_env("SYMP_TEST_KIMI_TRACE", trace_file)
      File.mkdir_p!(workspace)

      File.write!(kimi_binary, """
      #!/bin/sh
      trace_file="${SYMP_TEST_KIMI_TRACE:-/tmp/kimi-acp-cancel.trace}"
      count=0
      while IFS= read -r line; do
        count=$((count + 1))
        printf 'JSON:%s\\n' "$line" >> "$trace_file"

        case "$count" in
          1)
            printf '%s\\n' '{"id":1,"result":{"protocolVersion":1}}'
            ;;
          2)
            printf '%s\\n' '{"id":2,"result":{"sessionId":"sess-k6"}}'
            ;;
          3)
            printf '%s\\n' '{"id":3,"result":{"configOptions":[]}}'
            ;;
          *)
            sleep 0.1
            ;;
        esac
      done
      """)

      File.chmod!(kimi_binary, 0o755)

      write_workflow_file!(Workflow.workflow_file_path(),
        workspace_root: workspace_root,
        agent_kind: "kimi",
        kimi_command: "#{kimi_binary} acp"
      )

      assert {:ok, session} = AcpClient.start_session(workspace)
      assert :ok = AcpClient.stop_session(session)

      assert wait_for_trace(trace_file, "session/cancel", 2_000)
    after
      File.rm_rf(test_root)
    end
  end

  test "kimi config defaults apply when the kimi section is missing" do
    write_workflow_file!(Workflow.workflow_file_path())

    settings = Config.settings!()

    assert settings.agent.kind == :codex
    assert settings.kimi.command == "kimi acp"
    assert settings.kimi.mode == "auto"
    assert settings.kimi.mcp_servers == []
  end

  test "kimi config parses agent kind and kimi overrides" do
    write_workflow_file!(Workflow.workflow_file_path(),
      agent_kind: "kimi",
      kimi_command: "kimi acp --verbose",
      kimi_mode: "yolo",
      kimi_mcp_servers: [%{"name" => "docs", "type" => "http", "url" => "https://example.org/mcp"}]
    )

    settings = Config.settings!()

    assert settings.agent.kind == :kimi
    assert settings.kimi.command == "kimi acp --verbose"
    assert settings.kimi.mode == "yolo"

    assert settings.kimi.mcp_servers == [
             %{"name" => "docs", "type" => "http", "url" => "https://example.org/mcp"}
           ]
  end

  test "kimi config rejects an unknown agent kind" do
    write_workflow_file!(Workflow.workflow_file_path(), agent_kind: "bogus")

    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "kind"
  end

  test "kimi config rejects an unknown permission mode" do
    write_workflow_file!(Workflow.workflow_file_path(),
      agent_kind: "kimi",
      kimi_mode: "bogus"
    )

    assert {:error, {:invalid_workflow_config, message}} = Config.validate!()
    assert message =~ "mode"
  end

  defp trace_payload(line) do
    line
    |> String.trim_leading("JSON:")
    |> Jason.decode!()
  end

  defp wait_for_trace(trace_file, needle, timeout_ms) when timeout_ms >= 0 do
    contents =
      case File.read(trace_file) do
        {:ok, contents} -> contents
        {:error, _reason} -> ""
      end

    if String.contains?(contents, needle) do
      true
    else
      Process.sleep(50)
      wait_for_trace(trace_file, needle, timeout_ms - 50)
    end
  end

  defp wait_for_trace(_trace_file, _needle, _timeout_ms), do: false
end
