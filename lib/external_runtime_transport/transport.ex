defmodule ExternalRuntimeTransport.Transport do
  @moduledoc """
  Legacy compatibility facade above the Execution Plane-owned long-lived process
  transport substrate.
  """

  alias ExecutionPlane.Process.Transport, as: RuntimeTransport
  alias ExecutionPlane.Process.Transport.Delivery
  alias ExecutionPlane.Process.Transport.Error, as: RuntimeError
  alias ExecutionPlane.Process.Transport.Info, as: RuntimeInfo
  alias ExecutionPlane.Process.Transport.RunResult, as: RuntimeRunResult

  alias ExternalRuntimeTransport.{
    Command,
    ProcessExit,
    Transport.Error,
    Transport.Info,
    Transport.RunResult
  }

  alias ExternalRuntimeTransport.ExecutionSurface.Capabilities
  alias ExternalRuntimeTransport.Transport.Delivery, as: LegacyDelivery
  alias ExternalRuntimeTransport.Transport.{LegacySubscribers, TaggedRelay}

  @typedoc "Opaque transport reference."
  @type t :: pid()

  @typedoc "Legacy subscribers use `:legacy`; tagged subscribers use a reference."
  @type subscription_tag :: :legacy | reference()

  @typedoc "The tagged event atom prefix."
  @type event_tag :: atom()

  @typedoc "Generic execution-surface placement kind."
  @type surface_kind :: :local_subprocess | :ssh_exec | :guest_bridge

  @typedoc "Transport events delivered to subscribers."
  @type message ::
          {:transport_message, binary()}
          | {:transport_data, binary()}
          | {:transport_error, Error.t()}
          | {:transport_stderr, binary()}
          | {:transport_exit, ProcessExit.t()}
          | {event_tag(), reference(), {:message, binary()}}
          | {event_tag(), reference(), {:data, binary()}}
          | {event_tag(), reference(), {:error, Error.t()}}
          | {event_tag(), reference(), {:stderr, binary()}}
          | {event_tag(), reference(), {:exit, ProcessExit.t()}}

  @typedoc "Normalized transport event payload extracted from a mailbox message."
  @type extracted_event ::
          {:message, binary()}
          | {:data, binary()}
          | {:error, Error.t()}
          | {:stderr, binary()}
          | {:exit, ProcessExit.t()}

  @callback start(keyword()) :: {:ok, t()} | {:error, {:transport, Error.t()}}
  @callback start_link(keyword()) :: {:ok, t()} | {:error, {:transport, Error.t()}}
  @callback run(Command.t(), keyword()) ::
              {:ok, RunResult.t()} | {:error, {:transport, Error.t()}}
  @callback send(t(), iodata() | map() | list()) :: :ok | {:error, {:transport, Error.t()}}
  @callback subscribe(t(), pid()) :: :ok | {:error, {:transport, Error.t()}}
  @callback subscribe(t(), pid(), subscription_tag()) ::
              :ok | {:error, {:transport, Error.t()}}
  @callback unsubscribe(t(), pid()) :: :ok
  @callback close(t()) :: :ok
  @callback force_close(t()) :: :ok | {:error, {:transport, Error.t()}}
  @callback interrupt(t()) :: :ok | {:error, {:transport, Error.t()}}
  @callback status(t()) :: :connected | :disconnected | :error
  @callback end_input(t()) :: :ok | {:error, {:transport, Error.t()}}
  @callback stderr(t()) :: binary()
  @callback info(t()) :: Info.t()

  @spec start(keyword()) :: {:ok, t()} | {:error, {:transport, Error.t()}}
  def start(opts) when is_list(opts) do
    start_transport(opts, &RuntimeTransport.start/1)
  end

  @spec start_link(keyword()) :: {:ok, t()} | {:error, {:transport, Error.t()}}
  def start_link(opts) when is_list(opts) do
    start_transport(opts, &RuntimeTransport.start_link/1)
  end

  defp start_transport(opts, start) do
    opts = normalize_opts(opts)

    case Keyword.get(opts, :subscriber) do
      {pid, :legacy} when is_pid(pid) ->
        start_legacy_transport(opts, pid, start)

      _subscriber ->
        opts |> start.() |> normalize_transport_result()
    end
  end

  defp start_legacy_transport(opts, pid, start) do
    with_legacy_relay(pid, Keyword.fetch!(opts, :event_tag), fn relay, ref ->
      with {:ok, transport} <- start.(Keyword.put(opts, :subscriber, {relay, ref})),
           :ok <- TaggedRelay.attach_transport(relay, transport) do
        {:ok, transport}
      end
    end)
  end

  @spec run(Command.t(), keyword()) :: {:ok, RunResult.t()} | {:error, {:transport, Error.t()}}
  def run(%Command{} = command, opts \\ []) when is_list(opts) do
    command
    |> to_runtime_command()
    |> RuntimeTransport.run(normalize_opts(opts))
    |> normalize_run_result()
  end

  @spec send(t(), iodata() | map() | list()) :: :ok | {:error, {:transport, Error.t()}}
  def send(transport, message) when is_pid(transport),
    do: normalize_transport_result(RuntimeTransport.send(transport, message))

  @spec subscribe(t(), pid()) :: :ok | {:error, {:transport, Error.t()}}
  def subscribe(transport, pid) when is_pid(transport) and is_pid(pid),
    do: subscribe(transport, pid, :legacy)

  @spec subscribe(t(), pid(), subscription_tag()) :: :ok | {:error, {:transport, Error.t()}}
  def subscribe(transport, pid, :legacy) when is_pid(transport) and is_pid(pid) do
    unsubscribe(transport, pid)

    %LegacyDelivery{tagged_event_tag: event_tag} = delivery_info(transport)
    subscribe_legacy(transport, pid, event_tag)
  end

  def subscribe(transport, pid, tag)
      when is_pid(transport) and is_pid(pid) and is_reference(tag) do
    detach_legacy_subscriber(transport, pid)
    normalize_transport_result(RuntimeTransport.subscribe(transport, pid, tag))
  end

  def subscribe(_transport, _pid, tag) do
    {:error, {:transport, Error.invalid_options({:invalid_subscriber, tag})}}
  end

  @spec unsubscribe(t(), pid()) :: :ok
  def unsubscribe(transport, pid) when is_pid(transport) and is_pid(pid) do
    detach_legacy_subscriber(transport, pid)
    RuntimeTransport.unsubscribe(transport, pid)
  end

  defp subscribe_legacy(transport, pid, event_tag) do
    with_legacy_relay(pid, event_tag, fn relay, ref ->
      with :ok <- RuntimeTransport.subscribe(transport, relay, ref) do
        TaggedRelay.attach_transport(relay, transport)
      end
    end)
  end

  defp detach_legacy_subscriber(transport, pid) do
    for {relay, _value} <- Registry.lookup(LegacySubscribers, {transport, pid}) do
      RuntimeTransport.unsubscribe(transport, relay)
      TaggedRelay.stop(relay)
    end

    :ok
  end

  defp with_legacy_relay(pid, event_tag, callback) do
    ref = make_ref()

    with {:ok, relay} <-
           TaggedRelay.start(pid, :legacy,
             core_event_tag: event_tag,
             core_ref: ref,
             public_event_tag: event_tag,
             event_mapper: &[legacy_message(to_legacy_event(&1))]
           ) do
      case callback.(relay, ref) do
        {:error, _} = error ->
          TaggedRelay.stop(relay)
          normalize_transport_result(error)

        result ->
          result
      end
    end
  end

  @spec close(t()) :: :ok
  def close(transport) when is_pid(transport), do: RuntimeTransport.close(transport)

  @spec force_close(t()) :: :ok | {:error, {:transport, Error.t()}}
  def force_close(transport) when is_pid(transport),
    do: normalize_transport_result(RuntimeTransport.force_close(transport))

  @spec interrupt(t()) :: :ok | {:error, {:transport, Error.t()}}
  def interrupt(transport) when is_pid(transport),
    do: normalize_transport_result(RuntimeTransport.interrupt(transport))

  @spec status(t()) :: :connected | :disconnected | :error
  def status(transport) when is_pid(transport), do: RuntimeTransport.status(transport)

  @spec end_input(t()) :: :ok | {:error, {:transport, Error.t()}}
  def end_input(transport) when is_pid(transport),
    do: normalize_transport_result(RuntimeTransport.end_input(transport))

  @spec stderr(t()) :: binary()
  def stderr(transport) when is_pid(transport), do: RuntimeTransport.stderr(transport)

  @spec info(t()) :: Info.t()
  def info(transport) when is_pid(transport) do
    transport
    |> RuntimeTransport.info()
    |> to_legacy_info()
  end

  @spec extract_event(term()) :: {:ok, extracted_event()} | :error
  def extract_event({:transport_message, value}), do: {:ok, {:message, value}}
  def extract_event({:transport_data, value}), do: {:ok, {:data, value}}
  def extract_event({:transport_stderr, value}), do: {:ok, {:stderr, value}}
  def extract_event({:transport_error, %Error{} = value}), do: {:ok, {:error, value}}
  def extract_event({:transport_exit, %ProcessExit{} = value}), do: {:ok, {:exit, value}}

  def extract_event(message) do
    case RuntimeTransport.extract_event(message) do
      {:ok, event} -> {:ok, to_legacy_event(event)}
      :error -> :error
    end
  end

  @spec extract_event(term(), reference()) :: {:ok, extracted_event()} | :error
  def extract_event(message, ref) when is_reference(ref) do
    case RuntimeTransport.extract_event(message, ref) do
      {:ok, event} -> {:ok, to_legacy_event(event)}
      :error -> :error
    end
  end

  def extract_event(message, _ref), do: extract_event(message)

  @spec delivery_info(t()) :: LegacyDelivery.t()
  def delivery_info(transport) when is_pid(transport) do
    transport
    |> RuntimeTransport.delivery_info()
    |> to_legacy_delivery()
  end

  defp normalize_opts(opts) do
    opts
    |> Keyword.put_new(:event_tag, :external_runtime_transport)
    |> maybe_put_runtime_command(:command)
    |> maybe_put_runtime_command(:invocation_override)
  end

  defp maybe_put_runtime_command(opts, key) do
    case Keyword.get(opts, key) do
      %Command{} = command -> Keyword.put(opts, key, to_runtime_command(command))
      _other -> opts
    end
  end

  defp normalize_transport_result({:error, {:transport, %RuntimeError{} = error}}) do
    {:error, {:transport, to_legacy_error(error)}}
  end

  defp normalize_transport_result(other), do: other

  defp normalize_run_result({:ok, %RuntimeRunResult{} = result}),
    do: {:ok, to_legacy_run_result(result)}

  defp normalize_run_result(other), do: normalize_transport_result(other)

  defp to_runtime_command(%Command{} = command) do
    ExecutionPlane.Command.new(
      command.command,
      command.args,
      cwd: command.cwd,
      env: command.env,
      clear_env?: command.clear_env?,
      user: command.user
    )
  end

  defp to_legacy_command(nil), do: nil

  defp to_legacy_command(%ExecutionPlane.Command{} = command) do
    Command.new(
      command.command,
      command.args,
      cwd: command.cwd,
      env: command.env,
      clear_env?: command.clear_env?,
      user: command.user
    )
  end

  defp to_legacy_capabilities(nil), do: nil

  defp to_legacy_capabilities(capabilities) do
    capabilities
    |> Map.from_struct()
    |> Capabilities.new!()
  end

  defp to_legacy_delivery(nil), do: nil

  defp to_legacy_delivery(%Delivery{tagged_event_tag: tagged_event_tag}) do
    LegacyDelivery.new(tagged_event_tag)
  end

  defp to_legacy_error(%RuntimeError{} = error) do
    %Error{
      reason: error.reason,
      message: error.message,
      context: error.context
    }
  end

  defp to_legacy_process_exit(%ExecutionPlane.ProcessExit{} = exit) do
    %ProcessExit{
      status: exit.status,
      code: exit.code,
      signal: exit.signal,
      reason: exit.reason,
      stderr: exit.stderr
    }
  end

  defp to_legacy_run_result(%RuntimeRunResult{} = result) do
    %RunResult{
      invocation: to_legacy_command(result.invocation),
      output: result.output,
      stdout: result.stdout,
      stderr: result.stderr,
      exit: to_legacy_process_exit(result.exit),
      stderr_mode: result.stderr_mode
    }
  end

  defp to_legacy_info(%RuntimeInfo{} = info) do
    %Info{
      invocation: to_legacy_command(info.invocation),
      pid: info.pid,
      os_pid: info.os_pid,
      surface_kind: info.surface_kind,
      target_id: info.target_id,
      lease_ref: info.lease_ref,
      surface_ref: info.surface_ref,
      boundary_class: info.boundary_class,
      observability: info.observability,
      adapter_capabilities: to_legacy_capabilities(info.adapter_capabilities),
      effective_capabilities: to_legacy_capabilities(info.effective_capabilities),
      bridge_profile: info.bridge_profile,
      protocol_version: info.protocol_version,
      extensions: info.extensions,
      adapter_metadata: info.adapter_metadata,
      status: info.status,
      stdout_mode: info.stdout_mode,
      stdin_mode: info.stdin_mode,
      pty?: info.pty?,
      interrupt_mode: info.interrupt_mode,
      stderr: info.stderr,
      delivery: to_legacy_delivery(info.delivery)
    }
  end

  defp legacy_message({:message, value}), do: {:transport_message, value}
  defp legacy_message({:data, value}), do: {:transport_data, value}
  defp legacy_message({:stderr, value}), do: {:transport_stderr, value}
  defp legacy_message({:error, value}), do: {:transport_error, value}
  defp legacy_message({:exit, value}), do: {:transport_exit, value}

  defp to_legacy_event({:error, %RuntimeError{} = error}), do: {:error, to_legacy_error(error)}

  defp to_legacy_event({:exit, %ExecutionPlane.ProcessExit{} = exit}),
    do: {:exit, to_legacy_process_exit(exit)}

  defp to_legacy_event(event), do: event
end
