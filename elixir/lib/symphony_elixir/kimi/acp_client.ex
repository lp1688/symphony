defmodule SymphonyElixir.Kimi.AcpClient do
  @moduledoc """
  Minimal client for the Kimi Code ACP (`kimi acp`) JSON-RPC 2.0 stream over stdio.

  Mirrors the `SymphonyElixir.Codex.AppServer` public interface so `AgentRunner`
  can dispatch between runtimes on `agent.kind`.
  """

  require Logger
  alias SymphonyElixir.{Config, PathSafety, SSH}

  @initialize_id 1
  @session_new_id 2
  @session_config_id 3
  @session_prompt_id 4
  @port_line_bytes 1_048_576
  @max_stream_log_bytes 1_000
  @auto_approve_modes ["auto", "yolo"]
  @type session :: %{
          port: port(),
          metadata: map(),
          acp_session_id: String.t(),
          mode: String.t(),
          auto_approve_requests: boolean(),
          workspace: Path.t(),
          worker_host: String.t() | nil
        }

  @spec run(Path.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(workspace, prompt, issue, opts \\ []) do
    with {:ok, session} <- start_session(workspace, opts) do
      try do
        run_turn(session, prompt, issue, opts)
      after
        stop_session(session)
      end
    end
  end

  @spec start_session(Path.t(), keyword()) :: {:ok, session()} | {:error, term()}
  def start_session(workspace, opts \\ []) do
    worker_host = Keyword.get(opts, :worker_host)

    with {:ok, expanded_workspace} <- validate_workspace_cwd(workspace, worker_host),
         {:ok, port} <- start_port(expanded_workspace, worker_host) do
      metadata = port_metadata(port, worker_host)

      with {:ok, _initialize_result} <- send_initialize(port),
           {:ok, acp_session_id} <- new_session(port, expanded_workspace),
           :ok <- configure_permission_mode(port, acp_session_id) do
        mode = Config.settings!().kimi.mode

        {:ok,
         %{
           port: port,
           metadata: metadata,
           acp_session_id: acp_session_id,
           mode: mode,
           auto_approve_requests: mode in @auto_approve_modes,
           workspace: expanded_workspace,
           worker_host: worker_host
         }}
      else
        {:error, reason} ->
          stop_port(port)
          {:error, reason}
      end
    end
  end

  @spec run_turn(session(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run_turn(
        %{
          port: port,
          metadata: metadata,
          acp_session_id: acp_session_id,
          auto_approve_requests: auto_approve_requests,
          workspace: workspace
        },
        prompt,
        issue,
        opts \\ []
      ) do
    on_message = Keyword.get(opts, :on_message, &default_on_message/1)
    :ok = start_prompt(port, acp_session_id, prompt)

    turn_id = System.unique_integer([:monotonic, :positive])
    session_id = "#{acp_session_id}-#{turn_id}"
    Logger.info("Kimi ACP session started for #{issue_context(issue)} session_id=#{session_id}")

    emit_message(
      on_message,
      :session_started,
      %{
        session_id: session_id,
        thread_id: acp_session_id,
        turn_id: turn_id
      },
      metadata
    )

    case await_turn_completion(port, acp_session_id, workspace, on_message, auto_approve_requests) do
      {:ok, result} ->
        Logger.info("Kimi ACP session completed for #{issue_context(issue)} session_id=#{session_id}")

        {:ok,
         %{
           result: result,
           session_id: session_id,
           thread_id: acp_session_id,
           turn_id: turn_id
         }}

      {:error, reason} ->
        Logger.warning("Kimi ACP session ended with error for #{issue_context(issue)} session_id=#{session_id}: #{inspect(reason)}")

        emit_message(
          on_message,
          :turn_ended_with_error,
          %{
            session_id: session_id,
            reason: reason
          },
          metadata
        )

        {:error, reason}
    end
  end

  @spec stop_session(session()) :: :ok
  def stop_session(%{port: port, acp_session_id: acp_session_id}) when is_port(port) do
    if port_open?(port) do
      try do
        send_message(port, %{
          "method" => "session/cancel",
          "params" => %{"sessionId" => acp_session_id}
        })
      rescue
        ArgumentError -> :ok
      catch
        :exit, _reason -> :ok
      end
    end

    stop_port(port)
  end

  def stop_session(%{port: port}) when is_port(port) do
    stop_port(port)
  end

  defp port_open?(port) when is_port(port) do
    receive do
      {^port, {:exit_status, _status}} ->
        false
    after
      0 ->
        :erlang.port_info(port) != :undefined
    end
  end

  defp validate_workspace_cwd(workspace, nil) when is_binary(workspace) do
    expanded_workspace = Path.expand(workspace)
    expanded_root = Config.local_workspace_root()
    expanded_root_prefix = expanded_root <> "/"

    with {:ok, canonical_workspace} <- PathSafety.canonicalize(expanded_workspace),
         {:ok, canonical_root} <- PathSafety.canonicalize(expanded_root) do
      canonical_root_prefix = canonical_root <> "/"

      cond do
        canonical_workspace == canonical_root ->
          {:error, {:invalid_workspace_cwd, :workspace_root, canonical_workspace}}

        String.starts_with?(canonical_workspace <> "/", canonical_root_prefix) ->
          {:ok, canonical_workspace}

        String.starts_with?(expanded_workspace <> "/", expanded_root_prefix) ->
          {:error, {:invalid_workspace_cwd, :symlink_escape, expanded_workspace, canonical_root}}

        true ->
          {:error, {:invalid_workspace_cwd, :outside_workspace_root, canonical_workspace, canonical_root}}
      end
    else
      {:error, {:path_canonicalize_failed, path, reason}} ->
        {:error, {:invalid_workspace_cwd, :path_unreadable, path, reason}}
    end
  end

  defp validate_workspace_cwd(workspace, worker_host)
       when is_binary(workspace) and is_binary(worker_host) do
    cond do
      String.trim(workspace) == "" ->
        {:error, {:invalid_workspace_cwd, :empty_remote_workspace, worker_host}}

      String.contains?(workspace, ["\n", "\r", <<0>>]) ->
        {:error, {:invalid_workspace_cwd, :invalid_remote_workspace, worker_host, workspace}}

      true ->
        {:ok, workspace}
    end
  end

  defp start_port(workspace, nil) do
    executable = System.find_executable("bash")

    if is_nil(executable) do
      {:error, :bash_not_found}
    else
      port =
        Port.open(
          {:spawn_executable, String.to_charlist(executable)},
          [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            args: [~c"-lc", String.to_charlist(local_launch_command())],
            cd: String.to_charlist(workspace),
            env: tracker_secret_port_env(),
            line: @port_line_bytes
          ]
        )

      {:ok, port}
    end
  end

  defp start_port(workspace, worker_host) when is_binary(worker_host) do
    remote_command = remote_launch_command(workspace)
    SSH.start_port(worker_host, remote_command, line: @port_line_bytes)
  end

  defp local_launch_command do
    [
      tracker_secret_unset_command(),
      "exec #{Config.settings!().kimi.command}"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" && ")
  end

  defp remote_launch_command(workspace) when is_binary(workspace) do
    [
      "cd #{shell_escape(workspace)}",
      tracker_secret_unset_command(),
      "exec #{Config.settings!().kimi.command}"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" && ")
  end

  defp tracker_secret_port_env do
    tracker_secret_environment_names()
    |> Enum.map(fn name -> {String.to_charlist(name), false} end)
  end

  defp tracker_secret_unset_command do
    case tracker_secret_environment_names() do
      [] -> nil
      names -> "unset " <> Enum.join(names, " ")
    end
  end

  defp tracker_secret_environment_names do
    Config.settings!().tracker.secret_environment_names
    |> Enum.filter(fn name ->
      is_binary(name) and String.match?(name, ~r/^[A-Za-z_][A-Za-z0-9_]*$/)
    end)
  end

  defp port_metadata(port, worker_host) when is_port(port) do
    base_metadata =
      case :erlang.port_info(port, :os_pid) do
        {:os_pid, os_pid} ->
          %{kimi_acp_pid: to_string(os_pid)}

        _ ->
          %{}
      end

    case worker_host do
      host when is_binary(host) -> Map.put(base_metadata, :worker_host, host)
      _ -> base_metadata
    end
  end

  defp send_initialize(port) do
    send_message(port, %{
      "method" => "initialize",
      "id" => @initialize_id,
      "params" => %{
        "protocolVersion" => 1,
        "clientCapabilities" => %{
          "fs" => %{
            "readTextFile" => true,
            "writeTextFile" => true
          },
          "terminal" => false
        },
        "clientInfo" => %{
          "name" => "symphony-orchestrator",
          "title" => "Symphony Orchestrator",
          "version" => "0.1.0"
        }
      }
    })

    await_response(port, @initialize_id)
  end

  defp new_session(port, workspace) do
    send_message(port, %{
      "method" => "session/new",
      "id" => @session_new_id,
      "params" => %{
        "cwd" => workspace,
        "mcpServers" => Config.settings!().kimi.mcp_servers
      }
    })

    case await_response(port, @session_new_id) do
      {:ok, %{"sessionId" => acp_session_id}} when is_binary(acp_session_id) ->
        {:ok, acp_session_id}

      {:ok, other} ->
        {:error, {:invalid_session_payload, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp configure_permission_mode(port, acp_session_id) do
    mode = Config.settings!().kimi.mode

    send_message(port, %{
      "method" => "session/set_config_option",
      "id" => @session_config_id,
      "params" => %{
        "sessionId" => acp_session_id,
        "configId" => "mode",
        "value" => mode
      }
    })

    case await_response(port, @session_config_id) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("Kimi ACP session/set_config_option failed (#{inspect(reason)}); falling back to session/set_mode")

        send_message(port, %{
          "method" => "session/set_mode",
          "id" => @session_config_id,
          "params" => %{
            "sessionId" => acp_session_id,
            "modeId" => mode
          }
        })

        case await_response(port, @session_config_id) do
          {:ok, _} ->
            :ok

          {:error, fallback_reason} ->
            {:error, {:permission_mode_not_set, mode, fallback_reason}}
        end
    end
  end

  defp start_prompt(port, acp_session_id, prompt) do
    send_message(port, %{
      "method" => "session/prompt",
      "id" => @session_prompt_id,
      "params" => %{
        "sessionId" => acp_session_id,
        "prompt" => [
          %{
            "type" => "text",
            "text" => prompt
          }
        ]
      }
    })

    :ok
  end

  defp await_turn_completion(port, acp_session_id, workspace, on_message, auto_approve_requests) do
    receive_loop(
      port,
      acp_session_id,
      workspace,
      on_message,
      Config.settings!().codex.turn_timeout_ms,
      "",
      auto_approve_requests
    )
  end

  defp receive_loop(port, acp_session_id, workspace, on_message, timeout_ms, pending_line, auto_approve_requests) do
    receive do
      {^port, {:data, {:eol, chunk}}} ->
        complete_line = pending_line <> to_string(chunk)

        handle_incoming(
          port,
          acp_session_id,
          workspace,
          on_message,
          complete_line,
          timeout_ms,
          auto_approve_requests
        )

      {^port, {:data, {:noeol, chunk}}} ->
        receive_loop(
          port,
          acp_session_id,
          workspace,
          on_message,
          timeout_ms,
          pending_line <> to_string(chunk),
          auto_approve_requests
        )

      {^port, {:exit_status, status}} ->
        {:error, {:port_exit, status}}
    after
      timeout_ms ->
        {:error, :turn_timeout}
    end
  end

  defp handle_incoming(port, acp_session_id, workspace, on_message, data, timeout_ms, auto_approve_requests) do
    payload_string = to_string(data)

    case Jason.decode(payload_string) do
      {:ok, %{"id" => @session_prompt_id, "result" => result} = payload} ->
        emit_turn_event(on_message, :turn_completed, payload, payload_string, port, result)
        {:ok, result}

      {:ok, %{"id" => @session_prompt_id, "error" => error} = payload} ->
        emit_turn_event(on_message, :turn_failed, payload, payload_string, port, error)
        {:error, {:prompt_failed, error}}

      {:ok, %{"method" => method, "id" => id} = payload} when is_binary(method) ->
        handle_agent_request(
          port,
          acp_session_id,
          workspace,
          on_message,
          payload,
          payload_string,
          method,
          id,
          timeout_ms,
          auto_approve_requests
        )

      {:ok, %{"method" => method} = payload} when is_binary(method) ->
        emit_message(
          on_message,
          :notification,
          %{
            payload: payload,
            raw: payload_string
          },
          metadata_from_message(port, payload)
        )

        Logger.debug("Kimi ACP notification: #{inspect(method)}")

        receive_loop(port, acp_session_id, workspace, on_message, timeout_ms, "", auto_approve_requests)

      {:ok, payload} ->
        emit_message(
          on_message,
          :other_message,
          %{
            payload: payload,
            raw: payload_string
          },
          metadata_from_message(port, payload)
        )

        receive_loop(port, acp_session_id, workspace, on_message, timeout_ms, "", auto_approve_requests)

      {:error, _reason} ->
        log_non_json_stream_line(payload_string, "turn stream")

        if protocol_message_candidate?(payload_string) do
          emit_message(
            on_message,
            :malformed,
            %{
              payload: payload_string,
              raw: payload_string
            },
            metadata_from_message(port, %{raw: payload_string})
          )
        end

        receive_loop(port, acp_session_id, workspace, on_message, timeout_ms, "", auto_approve_requests)
    end
  end

  defp emit_turn_event(on_message, event, payload, payload_string, port, payload_details) do
    emit_message(
      on_message,
      event,
      %{
        payload: payload,
        raw: payload_string,
        details: payload_details
      },
      metadata_from_message(port, payload)
    )
  end

  defp handle_agent_request(
         port,
         acp_session_id,
         workspace,
         on_message,
         payload,
         payload_string,
         method,
         id,
         timeout_ms,
         auto_approve_requests
       ) do
    metadata = metadata_from_message(port, payload)

    event =
      case method do
        "session/request_permission" ->
          answer_permission_request(port, id, payload, auto_approve_requests)

        "fs/read_text_file" ->
          answer_read_text_file(port, id, payload, workspace)
          :fs_read_text_file

        "fs/write_text_file" ->
          answer_write_text_file(port, id, payload, workspace)
          :fs_write_text_file

        _other ->
          send_error_message(port, id, -32_601, "method not found")
          :unsupported_agent_request
      end

    emit_message(on_message, event, %{payload: payload, raw: payload_string}, metadata)

    receive_loop(port, acp_session_id, workspace, on_message, timeout_ms, "", auto_approve_requests)
  end

  defp answer_permission_request(port, id, payload, true = _auto_approve_requests) do
    options =
      payload
      |> Map.get("params", %{})
      |> Map.get("options", [])

    case permission_option(options, "allow") || first_permission_option(options) do
      %{"optionId" => option_id} ->
        send_message(port, %{
          "id" => id,
          "result" => %{"outcome" => %{"outcome" => "selected", "optionId" => option_id}}
        })

      _ ->
        send_message(port, %{
          "id" => id,
          "result" => %{"outcome" => %{"outcome" => "cancelled"}}
        })
    end

    :approval_auto_approved
  end

  defp answer_permission_request(port, id, payload, false = _auto_approve_requests) do
    options =
      payload
      |> Map.get("params", %{})
      |> Map.get("options", [])

    case permission_option(options, "reject") do
      %{"optionId" => option_id} ->
        send_message(port, %{
          "id" => id,
          "result" => %{"outcome" => %{"outcome" => "selected", "optionId" => option_id}}
        })

      _ ->
        send_message(port, %{
          "id" => id,
          "result" => %{"outcome" => %{"outcome" => "cancelled"}}
        })
    end

    :approval_denied
  end

  defp permission_option(options, kind_prefix) when is_list(options) do
    Enum.find(options, fn
      %{"kind" => kind} when is_binary(kind) -> String.starts_with?(kind, kind_prefix)
      _ -> false
    end)
  end

  defp permission_option(_options, _kind_prefix), do: nil

  defp first_permission_option([option | _]), do: option
  defp first_permission_option(_options), do: nil

  defp answer_read_text_file(port, id, payload, workspace) do
    params = Map.get(payload, "params", %{})

    with {:ok, path} <- resolve_workspace_path(Map.get(params, "path"), workspace),
         {:ok, content} <- read_text_file(path, Map.get(params, "line"), Map.get(params, "limit")) do
      send_message(port, %{"id" => id, "result" => %{"content" => content}})
    else
      {:error, reason} ->
        send_error_message(port, id, -32_602, "fs/read_text_file failed: #{inspect(reason)}")
    end
  end

  defp answer_write_text_file(port, id, payload, workspace) do
    params = Map.get(payload, "params", %{})
    content = Map.get(params, "content", "")

    with {:ok, path} <- resolve_workspace_path(Map.get(params, "path"), workspace),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, content) do
      send_message(port, %{"id" => id, "result" => %{}})
    else
      {:error, reason} ->
        send_error_message(port, id, -32_602, "fs/write_text_file failed: #{inspect(reason)}")
    end
  end

  defp resolve_workspace_path(path, _workspace) when not is_binary(path), do: {:error, {:invalid_path, path}}

  defp resolve_workspace_path(path, workspace) do
    expanded_path = Path.expand(path, workspace)

    with {:ok, canonical_path} <- PathSafety.canonicalize(expanded_path),
         {:ok, canonical_workspace} <- PathSafety.canonicalize(workspace) do
      if canonical_path == canonical_workspace or
           String.starts_with?(canonical_path <> "/", canonical_workspace <> "/") do
        {:ok, canonical_path}
      else
        {:error, {:path_outside_workspace, canonical_path, canonical_workspace}}
      end
    end
  end

  defp read_text_file(path, line, limit) do
    case File.read(path) do
      {:ok, content} ->
        {:ok, slice_content(content, line, limit)}

      {:error, reason} ->
        {:error, {:file_read_failed, reason}}
    end
  end

  defp slice_content(content, line, limit) when is_integer(line) and line >= 1 do
    lines = String.split(content, "\n")
    sliced = Enum.drop(lines, line - 1)

    sliced =
      case limit do
        limit when is_integer(limit) and limit >= 0 -> Enum.take(sliced, limit)
        _ -> sliced
      end

    Enum.join(sliced, "\n")
  end

  defp slice_content(content, _line, limit) when is_integer(limit) and limit >= 0 do
    content |> String.split("\n") |> Enum.take(limit) |> Enum.join("\n")
  end

  defp slice_content(content, _line, _limit), do: content

  defp await_response(port, request_id) do
    with_timeout_response(port, request_id, Config.settings!().codex.read_timeout_ms, "")
  end

  defp with_timeout_response(port, request_id, timeout_ms, pending_line) do
    receive do
      {^port, {:data, {:eol, chunk}}} ->
        complete_line = pending_line <> to_string(chunk)
        handle_response(port, request_id, complete_line, timeout_ms)

      {^port, {:data, {:noeol, chunk}}} ->
        with_timeout_response(port, request_id, timeout_ms, pending_line <> to_string(chunk))

      {^port, {:exit_status, status}} ->
        {:error, {:port_exit, status}}
    after
      timeout_ms ->
        {:error, :response_timeout}
    end
  end

  defp handle_response(port, request_id, data, timeout_ms) do
    payload = to_string(data)

    case Jason.decode(payload) do
      {:ok, %{"id" => ^request_id, "error" => error}} ->
        {:error, {:response_error, error}}

      {:ok, %{"id" => ^request_id, "result" => result}} ->
        {:ok, result}

      {:ok, %{"id" => ^request_id} = response_payload} ->
        {:error, {:response_error, response_payload}}

      {:ok, %{} = other} ->
        Logger.debug("Ignoring message while waiting for response: #{inspect(other)}")
        with_timeout_response(port, request_id, timeout_ms, "")

      {:error, _} ->
        log_non_json_stream_line(payload, "response stream")
        with_timeout_response(port, request_id, timeout_ms, "")
    end
  end

  defp log_non_json_stream_line(data, stream_label) do
    text =
      data
      |> to_string()
      |> String.trim()
      |> String.slice(0, @max_stream_log_bytes)

    if text != "" do
      if String.match?(text, ~r/\b(error|warn|warning|failed|fatal|panic|exception)\b/i) do
        Logger.warning("Kimi ACP #{stream_label} output: #{text}")
      else
        Logger.debug("Kimi ACP #{stream_label} output: #{text}")
      end
    end
  end

  defp protocol_message_candidate?(data) do
    data
    |> to_string()
    |> String.trim_leading()
    |> String.starts_with?("{")
  end

  defp issue_context(%{id: issue_id, identifier: identifier}) do
    "issue_id=#{issue_id} issue_identifier=#{identifier}"
  end

  defp stop_port(port) when is_port(port) do
    case :erlang.port_info(port) do
      :undefined ->
        :ok

      _ ->
        try do
          Port.close(port)
          :ok
        rescue
          ArgumentError ->
            :ok
        end
    end
  end

  defp emit_message(on_message, event, details, metadata) when is_function(on_message, 1) do
    message = metadata |> Map.merge(details) |> Map.put(:event, event) |> Map.put(:timestamp, DateTime.utc_now())
    on_message.(message)
  end

  defp metadata_from_message(port, payload) do
    port |> port_metadata(nil) |> maybe_set_usage(payload)
  end

  defp maybe_set_usage(metadata, payload) when is_map(payload) do
    usage =
      Map.get(payload, "usage") ||
        Map.get(payload, :usage) ||
        get_in(payload, ["params", "update", "usage"]) ||
        get_in(payload, ["params", "usage"])

    if is_map(usage) do
      Map.put(metadata, :usage, usage)
    else
      metadata
    end
  end

  defp maybe_set_usage(metadata, _payload), do: metadata

  defp shell_escape(value) when is_binary(value) do
    "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
  end

  defp default_on_message(_message), do: :ok

  defp send_message(port, message) do
    line =
      message
      |> Map.put_new("jsonrpc", "2.0")
      |> Jason.encode!()
      |> Kernel.<>("\n")

    Port.command(port, line)
  end

  defp send_error_message(port, id, code, message) do
    send_message(port, %{
      "id" => id,
      "error" => %{"code" => code, "message" => message}
    })
  end
end
