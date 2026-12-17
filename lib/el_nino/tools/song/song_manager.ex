defmodule ElNino.SongManager do
  # 5 minutes in milliseconds
  @timeout_time 5 * 60 * 1000
  @playlist_limit 20

  use GenServer, restart: :transient
  require Logger

  @doc """
  Starts the SongManager process.
  """
  def start_link([guild_id] = opts) do
    GenServer.start_link(__MODULE__, opts, name: via_guild_manager_registry(guild_id))
  end

  @impl true
  def init([guild_id]) do
    {:ok, %{guild_id: guild_id, status: :not_connected, song: nil, repeat: false, retries: 0, timer_ref: nil}}
  end

  def play(song, guild_id) do
    GenServer.call(via_guild_manager_registry(guild_id), {:play, song, guild_id})
  end

  def play_list(songs, guild_id) when is_list(songs) do
    GenServer.call(via_guild_manager_registry(guild_id), {:play_list, songs, guild_id})
  end

  def pause(guild_id) do
    GenServer.call(via_guild_manager_registry(guild_id), {:pause, guild_id})
  end

  def resume(guild_id) do
    GenServer.call(via_guild_manager_registry(guild_id), {:resume, guild_id})
  end

  def play_next(guild_id) do
    GenServer.call(via_guild_manager_registry(guild_id), {:play_next, guild_id})
  end

  def handle_load_failed(guild_id) do
    GenServer.call(via_guild_manager_registry(guild_id), {:handle_load_failed, guild_id})
  end

  def skip_all(guild_id) do
    GenServer.call(via_guild_manager_registry(guild_id), {:skip_all, guild_id})
  end

  def toggle_repeat(guild_id) do
    GenServer.call(via_guild_manager_registry(guild_id), {:toggle_repeat, guild_id})
  end

  def volume(volume, guild_id) do
    GenServer.call(via_guild_manager_registry(guild_id), {:volume, volume, guild_id})
  end

  def leave(guild_id) do
    GenServer.call(via_guild_manager_registry(guild_id), {:leave, guild_id})
  end

  def connected(guild_id) do
    GenServer.cast(via_guild_manager_registry(guild_id), {:connected, guild_id})
  end

  def disconnected(guild_id) do
    GenServer.cast(via_guild_manager_registry(guild_id), {:disconnected, guild_id})
  end

  def terminate(guild_id) do
    GenServer.cast(via_guild_manager_registry(guild_id), :terminate)
  end

  @impl true
  def handle_call({:play, song, guild_id}, _from, %{status: status} = state) do
    case status do
      :not_connected ->
        Logger.info(
          "SongManager: Received play command while not connected. Waiting for connection."
        )

        reply_and_update(
          {:ok, "Connecting to voice channel."},
          %{state | status: :connecting, song: song, retries: 0},
          guild_id
        )

      :waiting ->
        Logger.info("SongManager: Received play command while waiting. Updating song to #{song}.")

        ElNino.Lavalink.Client.update_player(
          :persistent_term.get(:lavalink_session_id),
          guild_id,
          encoded_track: song
        )

        reply_and_update(
          {:ok, "Song is now playing."},
          %{state | status: :playing, song: song, retries: 0},
          guild_id
        )

      _ ->
        Logger.info("SongManager: Received play command while #{status}. Adding song to queue.")
        ElNino.SongQueue.push(song, guild_id)
        reply_and_update({:ok, "Song was added to the queue."}, state, guild_id)
    end
  end

  @impl true
  def handle_call(
        {:play_list, [track | songs_tail] = playlist, guild_id},
        _from,
        %{status: status} = state
      ) do
    songs_tail = Enum.take(songs_tail, @playlist_limit) # prevent overloading the queue with too many songs at once
    # TODO: Ask the user if they want to add only the song or the playlist part too
    case status do
      :not_connected ->
        Logger.info(
          "SongManager: Received play_list command while not connected. Waiting for connection."
        )

        ElNino.SongQueue.push_list(songs_tail, guild_id)

        reply_and_update(
          {:ok, "Connecting to voice channel."},
          %{state | status: :connecting, song: track, retries: 0},
          guild_id
        )

      :waiting ->
        Logger.info(
          "SongManager: Received play command while waiting. Updating song to #{track}."
        )

        ElNino.Lavalink.Client.update_player(
          :persistent_term.get(:lavalink_session_id),
          guild_id,
          encoded_track: track
        )

        ElNino.SongQueue.push_list(songs_tail, guild_id)

        reply_and_update(
          {:ok, "Song is now playing."},
          %{state | status: :playing, song: track, retries: 0},
          guild_id
        )

      _ ->
        Logger.info(
          "SongManager: Received play_list command while #{status}. Adding songs to queue."
        )

        ElNino.SongQueue.push_list(playlist, guild_id)
        reply_and_update({:ok, "Songs were added to the queue."}, state, guild_id)
    end
  end

  @impl true
  def handle_call({:pause, guild_id}, _from, %{status: status} = state) do
    case status do
      :playing ->
        ElNino.Lavalink.Client.update_player(
          :persistent_term.get(:lavalink_session_id),
          guild_id,
          paused: true
        )

        reply_and_update({:ok, "Playback has been paused."}, %{state | status: :paused}, guild_id)

      :paused ->
        reply_and_update({:error, "Playback is already paused."}, state, guild_id)

      _ ->
        reply_and_update({:error, "Cannot pause."}, state, guild_id)
    end
  end

  @impl true
  def handle_call({:resume, guild_id}, _from, %{status: status} = state) do
    case status do
      :paused ->
        ElNino.Lavalink.Client.update_player(
          :persistent_term.get(:lavalink_session_id),
          guild_id,
          paused: false
        )

        reply_and_update({:ok, "Playback was resumed."}, %{state | status: :playing}, guild_id)

      :playing ->
        reply_and_update({:error, "Track is already playing."}, state, guild_id)

      _ ->
        reply_and_update({:error, "Unknown status."}, state, guild_id)
    end
  end

  @impl true
  def handle_call({:leave, guild_id}, _from, state) do
    Nostrum.Voice.leave_channel(guild_id)

    reply_and_update(
      {:ok, "Left voice channel."},
      %{state | status: :leaving, song: nil, retries: 0},
      guild_id
    )
  end

  @impl true
  def handle_call({:handle_load_failed, guild_id}, from, %{status: :playing, song: song} = state) do
    retries = Map.get(state, :retries, 0)

    if retries < 1 and not is_nil(song) do
      Logger.warning(
        "SongManager: Track failed to load in Lavalink on initial attempt. Automatically retrying playback once for guild #{guild_id}."
      )

      ElNino.Lavalink.Client.update_player(
        :persistent_term.get(:lavalink_session_id),
        guild_id,
        encoded_track: song
      )

      reply_and_update(
        {:ok, "Retrying track playback."},
        Map.put(state, :retries, retries + 1),
        guild_id
      )
    else
      Logger.info("SongManager: Retries exceeded or no track to retry. Playing next song.")
      handle_call({:play_next, guild_id}, from, Map.put(state, :retries, 0))
    end
  end

  @impl true
  def handle_call({:handle_load_failed, guild_id}, from, state) do
    handle_call({:play_next, guild_id}, from, state)
  end

  @impl true
  def handle_call({:play_next, guild_id}, _from, %{status: status} = state) do
    Logger.info(
      "SongManager: Received play_next command for guild #{guild_id}. Current status: #{status}"
    )

    case status do
      :playing ->
        Logger.info("SongManager: Received play_next command. Playing next song.")

        if state.repeat and not is_nil(state.song) do
          Logger.info(
            "SongManager: Repeat is enabled. Replaying current song and leaving the queue intact."
          )

          ElNino.Lavalink.Client.update_player(
            :persistent_term.get(:lavalink_session_id),
            guild_id,
            encoded_track: state.song
          )

          reply_and_update(
            {:ok, "Repeating current song."},
            %{state | status: :playing, retries: 0},
            guild_id
          )
        else
          case ElNino.SongQueue.pop(guild_id) do
            nil ->
              Logger.info("SongManager: No more songs in the queue. Waiting for new songs.")

              ElNino.Lavalink.Client.update_player(
                :persistent_term.get(:lavalink_session_id),
                guild_id,
                encoded_track: nil
              )

              reply_and_update(
                {:ok, "No more songs in the queue."},
                %{state | status: :waiting, song: nil, retries: 0},
                guild_id
              )

            next_song ->
              Logger.info("SongManager: Playing next song from queue: #{next_song}.")

              ElNino.Lavalink.Client.update_player(
                :persistent_term.get(:lavalink_session_id),
                guild_id,
                encoded_track: next_song
              )

              reply_and_update(
                {:ok, "Playing next song."},
                %{state | status: :playing, song: next_song, retries: 0},
                guild_id
              )
          end
        end

      :not_connected ->
        Logger.info("SongManager: Received play_next command while disconnected. Ignoring.")

        reply_and_update(
          {:error, "Bot not in a voice channel."},
          %{state | status: :not_connected, song: nil},
          guild_id
        )

      :waiting ->
        Logger.info("SongManager: Received play_next command while waiting. Ignoring.")

        reply_and_update(
          {:error, "No songs in queue."},
          %{state | status: :waiting, song: nil},
          guild_id
        )

      _ ->
        Logger.info("SongManager: Received play_next command while #{status}. Skipping action.")

        reply_and_update(
          {:error, "Probably not in a voice channel."},
          %{state | status: :waiting, song: nil},
          guild_id
        )
    end
  end

  @impl true
  def handle_call({:skip_all, guild_id}, _from, %{status: status} = state) do
    Logger.info(
      "SongManager: Received skip_all command for guild #{guild_id}. Current status: #{status}"
    )

    cond do
      status in [:playing, :paused] ->
        Logger.info("SongManager: Skipping all songs in the queue.")

        ElNino.SongQueue.clear(guild_id)
        ElNino.Lavalink.Client.update_player(
          :persistent_term.get(:lavalink_session_id),
          guild_id,
          encoded_track: nil
        )

        reply_and_update(
          {:ok, "All songs skipped."},
          %{state | status: :waiting, song: nil, retries: 0},
          guild_id
        )

      true ->
        Logger.info("SongManager: Received skip_all command while #{status}. Skipping action.")

        reply_and_update(
          {:ok, "Can't skip because bot is not playing or paused."},
          %{state | status: :waiting, song: nil, retries: 0},
          guild_id
        )
    end
  end

  @impl true
  def handle_call({:volume, volume, guild_id}, _from, state) do
    ElNino.Lavalink.Client.update_player(
      :persistent_term.get(:lavalink_session_id),
      guild_id,
      volume: volume
    )

    reply_and_update({:ok, "Volume set to #{volume}."}, state, guild_id)
  end

  @impl true
  def handle_call({:toggle_repeat, guild_id}, _from, %{repeat: repeat} = state) do
    Logger.info("SongManager: Repeat toggled to #{not repeat} for guild #{guild_id}.")

    reply_and_update(
      {:ok, "Repeat is now #{if repeat, do: "disabled", else: "enabled"}."},
      %{state | repeat: not repeat},
      guild_id
    )
  end

  @impl true
  def handle_cast({:disconnected, guild_id}, state) do
    Logger.info(
      "SongManager: Bot has been disconnected from the voice channel for Guild #{guild_id}."
    )

    ElNino.Lavalink.Client.destroy_player(
      :persistent_term.get(:lavalink_session_id),
      guild_id
    )

    :ets.delete(:voice_states, guild_id)
    ElNino.SongQueue.clear(guild_id)

    case state.status do
      :leaving ->
        Logger.info(
          "SongManager: Bot was leaving the voice channel for Guild #{guild_id}. No further action needed."
        )

      :leaving_timeout ->
        Logger.info(
          "SongManager: Bot was inactive and left the voice channel for Guild #{guild_id}."
        )

        if channel = ElNino.Discord.Common.get_last_channel_of_interaction(state.guild_id) do
          ElNino.Response.message_with_embed(
            channel,
            ElNino.Embeds.one_liner_author(
              "Bot has been inactive for 10 minutes and has left the voice channel."
            )
          )
        end

      _ ->
        Logger.info(
          "SongManager: Bot was forefully disconnected from the voice channel for Guild #{guild_id}. Cleaning up."
        )

        if channel = ElNino.Discord.Common.get_last_channel_of_interaction(state.guild_id) do
          ElNino.Response.message_with_embed(
            channel,
            ElNino.Embeds.one_liner_author("Bot has been kicked from the voice channel.")
          )
        end
    end

    noreply_and_update(
      %{state | status: :not_connected, song: nil, retries: 0},
      guild_id
    )
  end

  @impl true
  def handle_cast({:connected, guild_id}, %{status: status} = state) do
    case status do
      :connecting ->
        Logger.info(
          "SongManager: Connected to voice channel. Starting playback of #{state.song}."
        )

        ElNino.Lavalink.Client.update_player(
          :persistent_term.get(:lavalink_session_id),
          guild_id,
          encoded_track: state.song
        )

        noreply_and_update(%{state | status: :playing}, guild_id)

      :not_connected ->
        Logger.warning("SongManager: Received connected event while not connecting.")
        noreply_and_update(%{state | status: :waiting}, guild_id)

      _ ->
        noreply_and_update(state, guild_id)
    end
  end

  @impl true
  def handle_cast(:terminate, state) do
    ElNino.InteractiveSongController.update_state(state.guild_id, {:not_connected, nil, false})
    ElNino.InteractiveSongController.terminate(state.guild_id)

    {:stop, :normal, nil}
  end

  @impl true
  def handle_info(:inactivity_timeout, state) do
    Nostrum.Voice.leave_channel(state.guild_id)
    noreply_and_update(%{state | status: :leaving_timeout}, state.guild_id)
  end

  defp reply_and_update(response, new_state, guild_id) do
    updated_state = manage_timer(new_state)

    ElNino.InteractiveSongController.update_state(
      guild_id,
      {updated_state.status, updated_state.song, updated_state.repeat}
    )

    {:reply, response, updated_state}
  end

  defp noreply_and_update(new_state, guild_id) do
    updated_state = manage_timer(new_state)

    ElNino.InteractiveSongController.update_state(
      guild_id,
      {updated_state.status, updated_state.song, updated_state.repeat}
    )

    {:noreply, updated_state}
  end

  defp manage_timer(%{status: status, timer_ref: timer_ref} = state) do
    case status do
      s when s in [:not_connected, :connecting, :playing, :paused, :leaving, :leaving_timeout] ->
        %{state | timer_ref: cancel_timeout(timer_ref)}

      :waiting ->
        %{state | timer_ref: timer_ref || schedule_timeout()}
    end
  end

  defp schedule_timeout() do
    Process.send_after(self(), :inactivity_timeout, @timeout_time)
  end

  defp cancel_timeout(nil), do: nil

  defp cancel_timeout(timer_ref) do
    Process.cancel_timer(timer_ref)
    nil
  end

  def via_guild_manager_registry(guild_id) do
    ElNino.Common.via_registry(GuildSongManagerRegistry, guild_id)
  end
end
