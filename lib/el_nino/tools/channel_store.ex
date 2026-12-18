defmodule ElNino.ChannelStore do
  use GenServer

  def start_link(_) do
    GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  end

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)

    table_path = ~c"./storage/channels.dets"

    dir_path = Path.dirname(table_path)

    :ok = File.mkdir_p!(dir_path)

    {:ok, ref} = :dets.open_file(:channel_store, type: :set, file: table_path)

    {:ok, %{table: ref}}
  end

  @impl true
  def terminate(_reason, state) do
    :dets.close(state.table)
  end

  def put(guild_id, channel_id, thread_id \\ nil) do
    GenServer.call(__MODULE__, {:put, guild_id, %{channel_id: channel_id, thread_id: thread_id}})
  end

  def get(guild_id) do
    case GenServer.call(__MODULE__, {:get, guild_id}) do
      {:ok, %{channel_id: channel_id}} -> {:ok, channel_id}
      {:ok, channel_id} -> {:ok, channel_id}
      reply -> reply
    end
  end

  def get_thread(guild_id) do
    case GenServer.call(__MODULE__, {:get, guild_id}) do
      {:ok, %{thread_id: thread_id}} when not is_nil(thread_id) -> {:ok, thread_id}
      _ -> :not_found
    end
  end

  @impl true
  def handle_call({:put, guild_id, channel_id}, _from, state) do
    :dets.insert(state.table, {guild_id, channel_id})
    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:get, guild_id}, _from, state) do
    case :dets.lookup(state.table, guild_id) do
      [{^guild_id, channel_id}] -> {:reply, {:ok, channel_id}, state}
      [] -> {:reply, :not_found, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end
end
