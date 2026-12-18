defmodule ElNino.InteractiveSongController do
  use GenServer, restart: :transient
  require Logger

  def start_link(guild_id) do
    GenServer.start_link(__MODULE__, guild_id, name: via_tuple(guild_id))
  end

  def update_state(guild_id, playback_state) do
    ensure_started(guild_id)
    GenServer.cast(via_tuple(guild_id), {:update_state, playback_state})
  end

  def terminate(guild_id) do
    GenServer.cast(via_tuple(guild_id), :terminate)
  end

  def notify(guild_id, text) do
    ensure_started(guild_id)
    GenServer.cast(via_tuple(guild_id), {:notify, text})
  end

  defp via_tuple(guild_id) do
    {:via, Registry, {GuildInteractiveSongControllerRegistry, {__MODULE__, guild_id}}}
  end

  defp ensure_started(guild_id) do
    case DynamicSupervisor.start_child(
           GuildInteractiveSongControllerSupervisor,
           {__MODULE__, guild_id}
         ) do
      {:ok, _pid} ->
        :ok

      {:error, {:already_started, _pid}} ->
        :ok

      error ->
        Logger.error("Failed to start song controller for guild #{guild_id}: #{inspect(error)}")
        error
    end
  end

  @impl true
  def init(guild_id) do
    {:ok, %{guild_id: guild_id, message_id: nil}}
  end

  @impl true
  def handle_cast({:update_state, playback_state}, %{guild_id: guild_id, message_id: message_id} = state) do
    new_message_id =
      case ElNino.ChannelStore.get(guild_id) do
        {:ok, channel_id} ->
          embeds = build_embeds(guild_id, playback_state)

          components =
            build_components(disable_components(playback_state), style_components(playback_state))

          edit_or_ensure(channel_id, message_id, embeds, components)

        {:error, reason} ->
          Logger.error(
            "Error retrieving manager channel for guild #{guild_id}. Reason: #{inspect(reason)}"
          )

          message_id

        :not_found ->
          Logger.info("No manager channel found for guild #{guild_id}")
          message_id
      end

    {:noreply, %{state | message_id: new_message_id}}
  end

  @impl true
  def handle_cast(:terminate, %{guild_id: guild_id} = state) do
    Logger.info("Terminating InteractiveSongController for guild #{guild_id}.")
    {:stop, :normal, state}
  end

  @impl true
  def handle_cast({:notify, text}, state) do
    case ensure_thread(state.guild_id) do
      {:ok, thread_id} ->
        embed = ElNino.Embeds.one_liner_author(text)

        case Nostrum.Api.Message.create(thread_id, %{embeds: [embed]}) do
          {:ok, _} ->
            :ok

          {:error, %Nostrum.Error.ApiError{status_code: 404}} ->
            Logger.warning(
              "Commands thread #{thread_id} for guild #{state.guild_id} no longer exists. Creating a new one."
            )

            recreate_and_notify(state.guild_id, embed)

          {:error, reason} ->
            Logger.error(
              "Failed to log to commands thread for guild #{state.guild_id}: #{inspect(reason)}"
            )
        end

      :error ->
        :ok
    end

    {:noreply, state}
  end

  defp recreate_and_notify(guild_id, embed) do
    with {:ok, thread_id} <- create_thread(guild_id),
         {:ok, _} <- Nostrum.Api.Message.create(thread_id, %{embeds: [embed]}) do
      :ok
    else
      error ->
        Logger.error(
          "Failed to recreate commands thread for guild #{guild_id}: #{inspect(error)}"
        )
    end
  end

  defp edit_or_ensure(channel_id, nil, embeds, components) do
    case ensure_one_message(channel_id) do
      {:ok, %Nostrum.Struct.Message{id: id}} ->
        {:ok, _} =
          Nostrum.Api.Message.edit(channel_id, id,
            content: "",
            embeds: embeds,
            components: components
          )

        id

      {:error, _} ->
        nil
    end
  end

  defp edit_or_ensure(channel_id, message_id, embeds, components) do
    case Nostrum.Api.Message.edit(channel_id, message_id,
           content: "",
           embeds: embeds,
           components: components
         ) do
      {:ok, _} ->
        message_id

      {:error, _} ->
        edit_or_ensure(channel_id, nil, embeds, components)
    end
  end

  defp build_embeds(guild_id, state) do
    thread_url = thread_url(guild_id)

    case state do
      {:not_connected, _, _} ->
        [
          ElNino.Embeds.two_liner_author_description(
            "Bot is not connected to a voice channel.",
            "Use the `/play` command to start playing music."
          )
          |> ElNino.Embeds.put_thread_link(thread_url)
        ]

      {:connecting, _, _} ->
        [
          ElNino.Embeds.two_liner_author_description(
            "Bot is connecting to a voice channel.",
            "Please wait while the bot connects."
          )
          |> ElNino.Embeds.put_thread_link(thread_url)
        ]

      {:waiting, _, _} ->
        [
          ElNino.Embeds.two_liner_author_description(
            "Bot is waiting for a song to be added to the queue.",
            "Please add a song using the `/play` command."
          )
          |> ElNino.Embeds.put_thread_link(thread_url)
        ]

      {:leaving, _, _} ->
        [
          ElNino.Embeds.two_liner_author_description(
            "Bot is leaving the voice channel.",
            "No further action is needed."
          )
          |> ElNino.Embeds.put_thread_link(thread_url)
        ]

      {:leaving_timeout, _, _} ->
        [
          ElNino.Embeds.two_liner_author_description(
            "Bot has been inactive and left the voice channel.",
            "No further action is needed."
          )
          |> ElNino.Embeds.put_thread_link(thread_url)
        ]

      {:playing, song_payload, _repeat} ->
        Logger.info(
          "Bot is playing a song in guild #{guild_id}. Updating message with current song."
        )

        song = ElNino.Lavalink.Client.decode_track(song_payload)["info"]

        [
          ElNino.Embeds.queue_embed(ElNino.SongQueue.get_all(guild_id)),
          ElNino.Embeds.current_song_embed(
            song["title"],
            song["uri"],
            song["author"],
            song["artworkUrl"],
            song["length"],
            "Currently playing",
            thread_url
          )
        ]

      {:paused, song_payload, _repeat} ->
        Logger.info("Bot is paused in guild #{guild_id}. Updating message with current song.")
        song = ElNino.Lavalink.Client.decode_track(song_payload)["info"]

        [
          ElNino.Embeds.queue_embed(ElNino.SongQueue.get_all(guild_id)),
          ElNino.Embeds.current_song_embed(
            song["title"],
            song["uri"],
            song["author"],
            song["artworkUrl"],
            song["length"],
            "Bot is paused.",
            thread_url
          )
        ]
    end
  end

  defp thread_url(guild_id) do
    case ensure_thread(guild_id) do
      {:ok, thread_id} -> "https://discord.com/channels/#{guild_id}/#{thread_id}"
      :error -> nil
    end
  end

  defp ensure_thread(guild_id) do
    case ElNino.ChannelStore.get_thread(guild_id) do
      {:ok, thread_id} ->
        if thread_exists?(thread_id) do
          {:ok, thread_id}
        else
          Logger.warning(
            "Commands thread #{thread_id} for guild #{guild_id} no longer exists. Creating a new one."
          )

          create_thread(guild_id)
        end

      :not_found ->
        create_thread(guild_id)
    end
  end

  defp thread_exists?(thread_id) do
    match?({:ok, _}, Nostrum.Api.Channel.get(thread_id))
  end

  defp create_thread(guild_id) do
    with {:ok, channel_id} <- ElNino.ChannelStore.get(guild_id),
         {:ok, thread} <-
           Nostrum.Api.Thread.create(channel_id, %{
             name: "Commands Thread",
             type: 11,
             auto_archive_duration: 10080
           }) do
      ElNino.ChannelStore.put(guild_id, channel_id, thread.id)

      Nostrum.Api.Message.create(thread.id, %{
        embeds: [
          ElNino.Embeds.two_liner_author_description(
            "Commands Thread created.",
            "This thread logs bot events for the manager channel."
          )
        ]
      })

      {:ok, thread.id}
    else
      error ->
        Logger.error("Failed to ensure commands thread for guild #{guild_id}: #{inspect(error)}")
        :error
    end
  end

  defp ensure_one_message(channel_id) do
    bot_id = Nostrum.Cache.Me.get().id

    case Nostrum.Api.Channel.messages(channel_id, 100) do
      {:ok, []} ->
        Nostrum.Api.Message.create(channel_id, %{
          embeds: [
            ElNino.Embeds.two_liner_author_description(
              "Bot is not connected to a voice channel.",
              "Use the `/play` command to start playing music."
            )
          ]
        })

      {:ok, [%Nostrum.Struct.Message{author: %{id: id}} = message]} when id == bot_id ->
        {:ok, message}

      {:ok, messages} ->
        message_ids = Enum.map(messages, fn %Nostrum.Struct.Message{id: id} -> id end)
        Nostrum.Api.Channel.bulk_delete_messages(channel_id, message_ids)
        ensure_one_message(channel_id)

      {:error, reason} ->
        Logger.error(
          "Error retrieving messages for channel #{channel_id}. Reason: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp build_components([pause?, resume?, skip?, add?, skip_all?, repeat?], [
         pause_style,
         resume_style,
         skip_style,
         skip_all_style,
         repeat_style
       ]) do
    [
      %{
        type: 1,
        components: [
          %{
            type: 2,
            style: pause_style,
            custom_id: "music_pause",
            label: "Pause",
            disabled: pause?
          },
          %{
            type: 2,
            style: resume_style,
            custom_id: "music_resume",
            label: "Resume",
            disabled: resume?
          },
          %{type: 2, style: skip_style, custom_id: "music_skip", label: "Skip", disabled: skip?},
          %{type: 2, style: skip_all_style, custom_id: "music_skip_all", label: "Skip All", disabled: skip_all?},
          %{type: 2, style: repeat_style, custom_id: "music_repeat", label: "Repeat", disabled: repeat?}
        ]
      },
      %{
        type: 1,
        components: [
          %{type: 2, style: 1, custom_id: "music_add", label: "Add Song", disabled: add?}
        ]
      }
    ]
  end

  defp disable_components(state) do
    case state do
      {:not_connected, _, _} ->   [true,  true,   true,   false, true,  true]
      {:connecting, _, _} ->      [true,  true,   true,   false, true,  true]
      {:waiting, _, _} ->         [true,  true,   true,   false, true,  true]
      {:playing, _, _repeat?} ->  [false, true,   false,  false, false, false]
      {:paused, _, _repeat?} ->   [true,  false,  false,  false, false, false]
      {:leaving, _, _} ->         [true,  true,   true,   false, true,  true]
      {:leaving_timeout, _, _} -> [true,  true,   true,   false, true,  true]
    end
  end

  defp style_components(state) do
    repeat_style =
      case state do
        {status, _, true} when status in [:playing, :paused] -> 3
        _ -> 2
      end

    [2, 2, 2, 2, repeat_style]
  end
end
