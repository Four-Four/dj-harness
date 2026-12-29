# DJ Harness

DJ Harness is a Mac app that lets a language model play a DJ set from your music library. Ask for a sound, change direction mid-set, or ask why a record is playing.

The model can search the library, listen to excerpts, rehearse a blend and change the arrangement before you hear it. The Mac keeps time and renders four decks, a sampler and effects. The music keeps playing while the model considers the next transition.

To see how it works, start with the [DJ brief](Sources/FourFourRadio/Director/DJTurn.swift), the [tools the model can call](Sources/FourFourRadio/Director/ToolCatalog.swift) or the [architecture diagram](#follow-a-request-through-the-code).

The [technical reference](Documentation/TechnicalReference.md) covers the model API, playback engine and storage. It includes the tool schemas and a two-deck example with the calls and results from a local test.

## Build and play

Use macOS 14 or later and a Swift toolchain with Swift Testing. These commands run from the directory that contains this file.

```sh
sh Scripts/build-app.sh
```

The script builds the app, signs it for local use, checks the signature and runs a self-test with generated audio. You can run this check without a music library, model account or Demucs installation. Open the app at the path printed at the end.

Read [Privacy and costs](#privacy-and-costs) before connecting a model. A remote model can receive track information and audio excerpts.

1. In **Settings → Music source**, choose an audio folder or a rekordbox XML export. Both work without a database key. To read a rekordbox database directly, choose `master.db`, enter your own database key and select **Save in Keychain**. **Forget** removes that key. The reader opens a read-only transaction.
2. In **Settings → AI model**, choose a provider, model and budget. Check the models available to your account. A provider API key and a database key have different purposes and separate Keychain entries.
3. In **Settings → Playback**, check the output device and mix preferences. Start with a request such as “Play warm Detroit house for the next hour. Leave room for long percussion blends.”
4. Open **DJ Activity** to see the work behind the music. Try a follow-up such as “What else did you consider for the last transition?” The player can continue while the model thinks.

After you change your collection, select **Settings → Music source → Re-sync rekordbox**. If you use XML, export to the same file first. For an audio folder, select **Rescan folder**. Playback and the queue continue during the update.

## Sampler and drum machine

With **Use analysed mix points** enabled, the DJ can build a pattern from local cuts, drum stems and original sounds, hear a rehearsal where audio is enabled, and revise individual lanes. A pattern plays on channel 5 alongside all four music decks. The [groovebox reference](Documentation/Groovebox.md) gives the tool calls, limits and examples through build 116.

## Arrange a response, change a rhythm or capture a layer

Build 128 adds these options when **Use analysed mix points** is on.

- Ask the DJ to let an instrumental part through between vocal lines. On a layer, `answer` measures the selected deck's isolated stem or the cached vocals of a full record. The player opens the layer only in gaps long enough for the answer. The deck label A1 means the part answers deck 1.
- Ask for a gradual exchange between two drum patterns. `groovebox` accepts `based_on`, `morph_to` and `cycles`. Matching lane names keep hits in the same sixteenth together. The first cycle uses the old pattern and the final cycle uses the new one.
- Try a different pad or transpose a sampler part of a recalled arrangement. With `compose_passage`, use `edits` and its one-based `part` number. The original score remains available.
- During an arranged passage ask for just the percussion deck, the shared effects return or a combination of channels from a recent moment. Use `sample_bank` to check the available beat ranges. Each channel follows the fade back to the lead deck. Channels are captured before the master limiter. Omit `channels` for the limited master. A cut must stay on one side of a seek. These recordings are temporary until saved to the repertoire.

The recorder leaves room for peaks after converting the signal to 44.1 kHz and before writing 16-bit samples. The playback signal stays unchanged.

## Reuse the rhythm of a recording

In build 127 the DJ can play the timing and accents of one sound with another. Try “Take the high percussion from this track, play the rhythm on a rimshot and let me hear it over the next track.” The Mac measures the attacks and prepares a pattern. The DJ can rehearse it before scheduling it on deck 5.

Cut four beats with `sample_bank`. Use the returned key in a `groovebox` request. Here the pattern repeats twice at 125 BPM. Only the rimshot plays.

```json
{
  "name": "Pickup",
  "beats": 8,
  "bpm": 125,
  "lanes": [
    {"name": "top", "sound": "rim", "groove": {"key": "PAD", "band": "high", "min_velocity": 0.5}}
  ]
}
```

- Use `full`, `low` or `high` for the whole signal, bass pulses or bright attacks. Several instruments may trigger the same band. A drum stem can help. The detector keeps up to 64 of the strongest attacks. `min_velocity` removes weaker hits. Pattern swing leaves measured timing alone.
- For a cut made in seconds, give the source tempo inside `groove`. A beat cut already has a length in beats. To inspect counts without sending a list of hits, use `sample_bank` with `groove_key`, `band` and `summary_only: true`.
- To change just the sound, use `groovebox` with `{"based_on":"PATTERN_KEY","lanes":[{"name":"top","sound":"hat"}]}`. A patch or a single pad key also works.
- To keep a rhythm across sets and models, use `repertoire` with `{"action":"save","name":"Pickup","key":"PAD","groove_only":true,"band":"high"}`. The saved item contains timing and accents without audio. Use `"groove":{"item":"ITEM_ID"}` on a lane even after the source pad expires.

## Rearrange a sampled phrase

Build 126 adds a `slice_set` to the result of a `sample_bank` edit with `slice_beats`. The DJ can now use all 16 slices on a single groovebox lane. Each slice also has a separate pad key.

For example, cut four beats into half beats. Pass the returned `slice_set` as `sound` in a `groovebox` request.

```json
{
  "name": "Answer",
  "beats": 4,
  "bpm": 125,
  "lanes": [
    {"name": "voice", "sound": "SLICE_SET", "order": [1, 2, 0, -4, 6, 6, 7, 8]},
    {"name": "hat", "sound": "hat", "grid": "..x."}
  ]
}
```

The numbers refer to positions in the original phrase. Zero leaves a rest. A negative number plays that slice backwards. The last four steps above play slice 6 twice, then 7 and 8. Use zero for any silent position the sampler skipped.

The order repeats to fill the pattern. Each step lasts one source slice in beats unless you set `step_beats`. The app fits the audio to the lead tempo and preserves pitch. It can stretch a cut to 50–200% of its original duration. Set `fit` to `false` for native speed. The next step cuts off the sound, even if that step is a rest.

Use `sample_bank` with the pattern key, for example `{"check_key":"PATTERN_KEY","solo_lanes":["voice"],"bpm":125}`. Use `hear_key` for audio. Use `mute_lanes` to hear everything except the named lanes. Both controls keep the timing of hits that cut off another sound. The preview keeps the mix level and reports any extra attenuation it needs to prevent overload.

Use the pattern key as the sampler on deck 5. In the deck display, the number and direction refer to the first active slice lane. The DJ can change the order with `based_on` and a complete replacement lane. Saved patterns retain the edits they use and check the original files on recall.

## Check a sample in the mix

In build 125, the DJ can cut a phrase from a track or a prepared stem by beat count. For example, `sample_bank` with `id`, `name`, `start_seconds`, `beats: 4` and `slice_beats: 0.5` makes eight half-beat pads. The first cut uses the nearest grid beat. Later cuts follow local tempo changes. If the grid is missing, the tool uses the exact cue and the track BPM and labels the estimate. Use `seconds` instead of `beats` for a precise edit without snapping.

Omit `slice_beats` to keep the phrase on one pad. A batch can contain up to 16 pads and 16 seconds of audio. Each pad can last up to 8 seconds. The tool lists silent slices by number and skips them. Each remaining key works in the groovebox or on deck 5.

To test a four-beat cut at 125 BPM, use `{"check_key":"PAD","bpm":125,"repeat_beats":4}` with the returned key. A two-second sample loses its last 80 ms when it repeats every 1.92 seconds. The report estimates the time cut off or the gap before the next hit. Silence inside the sample is separate. Add `"hit":{"beat":0,"duration_beats":4}` to compare a version that fits the whole phrase without changing pitch. With audio enabled, `hear_key` and the same repeat settings send up to one second on each side of the first repeat. To use that version, include the same repeat and hit in the sampler part.

`sample_bank` with `check_key` measures a pad locally. Supply `bpm` and `hit` at beat zero to test a specific pitch, duration and gate. With audio access, use `hear_key` instead to hear the processed result. For patterns, the model can set the preview tempo and check tuning changes within individual lanes.

`compose_passage` flags large pitch or speed changes and suggests beats to check for overlapping musical parts. `check_handoff` measures which parts share the midrange in a rendered excerpt. Use `solo_parts` or `mute_parts` with this check or with `rehearse_passage` to compare one part at a time. Part numbers start at 1 in the draft. A new draft can remove individual layers with `remove_parts` or replace one pad with `replace_part` and a complete sampler part. Neither operation changes the original score.

When you ask to start a set, the DJ can call `start_opening` with one library ID and plan the next records while the opener plays. For a layered opening it can prepare the whole passage first. The tool can replace a paused set. It is unavailable while music is playing.

## Inspect and compare transitions

`check_plan` tests a proposed order against the exact passage IDs, pair auditions and timing directions the DJ intends to submit. Include the outgoing record in `order`. For example, `{"order":["a","b","c"],"use_passages":["draft-1"],"use_auditions":["mix-2"],"mix_intents":[{"id":"b","play_through":94}]}`. Use real IDs returned during the current turn. The result reports incompatible cues, duplicate exits, missing leads or insufficient time for tempo recovery. The check opens no players, changes no queue and sends no audio. The live renderer can advance while the DJ is working. Use `deck_status` to check its position.

When the DJ submits a choice, the app checks the final timing directions before preparing the passage players. A conflict gives the DJ a chance to change the plan. If the same conflict repeats or the request limit is reached, the app omits the conflicting choices and keeps compatible ones. A layer over one continuing lead can play before `play_through`. Protection still applies to every part.

After `rehearse_passage`, the Mac keeps up to four full-mix excerpts for this planning turn. Revising a passage with `based_on` checks the latest rehearsed window at the same beat and duration. The `window_check` result reports what changed in that excerpt. Solo and muted checks stay separate. A new tempo or a shorter arrangement may require a new window.

With **Use analysed mix points** on, the DJ can try different versions without changing the queue. Each tool is optional. The app does not score the versions or choose a winner.

- `inspect_region` maps up to 64 bars of a known recording. It reports the source times, changes in level and low end, estimated attacks, dominant pitch class, possible loops and available vocal evidence. Set `group_bars` to 1, 2, 4 or 8. When the file has no reliable grid, the result identifies the estimate. Missing voice data means unknown.
- `compose_passage` accepts `stem_moves` on any record part, including the lead. This needs four aligned stems. The deck display shows the gain percentages for drums (D), bass (B), vocals (V) and instruments (I). E and R mark echo and reverb sends. Set two moves on the same stem to define a ramp. For example, gain 1 at beat 12 and gain 0 at beat 16 fades the drums over four beats. A revision replaces that part’s stem moves. An empty list clears them.
- `compare_transitions` renders two to four variants on the Mac. It measures a window of 1–12 seconds in each. Supply a pair of track IDs and alternative mix settings, or a passage ID, beat and optional edits for each version. Use the same offset or passage beat to compare the same moment. Results include output levels, bass overlap and, when evidence permits, vocal overlap and attack timing. Two attacks can be intentional. The measurements cannot tell whether a transition sounds good.

The default comparison returns measurements. If audio is enabled, the model can add `"listen": true` to receive every version in its next request. For example, three four-second versions use 12 seconds of the clip allowance. The app reuses each render and attenuates the mono previews to the same RMS level. Measurements and playback keep the original levels. A failed version or a near-silent downmix withholds the whole group. To hear only one excerpt, use `audition_transition` or `rehearse_passage`. The model can select a version using `use_auditions` or `use_passages`.

When the model schedules a multi-deck passage, the player keeps its cached full-mix rehearsal windows. Build 122 also checks two-track transitions selected with `use_auditions`. The app retains the last four stereo pair renders per planning turn. Earlier choices remain playable. The reference starts at the requested offset from the exact sample where the scheduled overlap began, including any audio before the overlap. After the output device reports playback of a complete window, the Mac compares both channels with the rehearsal before local volume. **Activity → Master signal** and `review_performance` show the results. The model also gets the two latest checks with the next planning request. A common offset measures how much the whole mix moved, up to 10 ms in either direction. It cannot identify a late kick on one deck. An exact match can still sound bad if the rehearsal did too.

The app skips incomplete, interrupted or protected windows. Solo and muted auditions cannot serve as full-mix references. Comparisons run in the background with room for four pending checks. The app keeps the latest 12 results. The checks require a cached rehearsal and a scheduled mix. They cannot detect a muted speaker or a fault downstream of the Mac.

## Search, perform and recall

**Settings → Music source → Index musical passages** starts on by default. A background task checks existing results first, then measures one local recording at a time. Pause it to keep using the existing results. Re-sync after changing files, grids or stems, or after new mix point analysis becomes available. The app skips network volumes and cloud placeholders. Measurements stay in the library cache. A song needs at least two complete bars for a result.

- `find_passages` returns one best window per matching recording. Choose 2, 4, 8 or 16 bars. Windows start every two bars. For example, `{"kind":"percussion","bars":8}` favours attacks with little bass. `{"kind":"sustained","chord":"minor","bars":2}` checks for three simultaneous pitch classes. `rhythm` compares attack positions in two bars with a reference ID and time. `build` looks for rising levels. `isolated_vocal` needs voice evidence, few attacks and little bass. These estimates can miss a vocal, mistake harmonics for a chord or count a drum fill as a build. Check the timing source and listen before relying on a match.
- `deck_status` gives the active score and the beat the engine is rendering. This beat can be ahead of playback. `revise_passage` can change a running arrangement at a future whole beat. For example, `{"passage":"live-id","at_beat":24,"edits":[{"part":2,"end":48},{"part":1,"move":{"beat":32,"low":0}}]}` extends part 2 to beat 48 and sets the low band of part 1 to zero by beat 32. The last lead must cover the whole passage. Use `add_parts` for new layers. To return to the current lead, use `exit_beats` alone with the ID and start beat. The fade must finish before the next lead change. Use `shape_delay` to change feedback on an echo that is already playing. The engine accepts one pending edit. A late request leaves the original score playing. Check the receipt to distinguish an accepted edit from a played edit.
- On sampler channel 5, `{"beat":0,"pitch":5,"duration_beats":2}` plays the complete cut five semitones higher over two beats. Use `keep_duration:true` instead of `duration_beats` to hold the original duration. The permitted range is half to twice the cut length. A gate can still shorten a hit. `preserve_formants:true` estimates vocal cycles for solo voices. Results vary on noisy vocals and chords. Without these options pitch changes speed.
- `review_performance` reports the recent master bounds and completed recordings. The recent buffer contains up to 128 beats. Recording starts only when the listener chooses Record. For WAV files made in the default recordings folder from build 111 onwards, the app keeps a local timeline of deck changes and control snapshots. Pass a recording ID alone for its timeline. Request 1–12 seconds with an optional start time, a passage ID and beat, or an audition ID and offset. For the last played passage, supply its ID and beat without a start time to align the two clips automatically. To compare another passage, supply `start_seconds` on the master clock. A report includes up to 12 control changes, sampled across the requested interval. Measurements use the master before speaker volume. The sample difference depends on alignment and sample rate conversion. It cannot verify what a speaker reproduced. Only `listen:true` requests an audio upload and spends clip seconds. The separate automatic set review uses text.
- `repertoire` keeps named items for this library across new chats, sets and models. Save a passage, an audition ID or a sample key. Add the sample tempo to store estimated groove hits. Search by title, credits or notes. Annotate listener feedback and ideas for adapting an item. Recall prepares the item for editing or rehearsal. It does not queue it. To restore recorded sounds the library must still contain the original files. A saved rhythm can be applied to a new sound without them. Saving a master cut stores up to eight seconds of audio locally and keeps the IDs of its source tracks. Other items keep source references and control settings.

With analysed mix points on, **Activity → Master signal** shows the last four seconds of completed stereo audio before local volume. The Mac checks every two seconds when time permits. It reports level changes, close bass attacks and pulse movement against the deck tempo. Vocal and layer counts come from mixer controls. A warning can be a deliberate musical effect. These measurements never move a fader, reject a track or trigger a paid model call.

## Review past sets

Choose **Window → Recordings** (Shift-Command-R) to browse finished sets from this library. Select a track change or drag the slider. The play button previews through the Mac output at the station volume. Pause live playback first. Renamed WAVs can be found in the same folder if their file identity, length and modification time still match. Missing audio leaves the timeline available.

**Lead changes** shows when the lead changed, even if the same tracks continued playing on other decks. Recordings made before build 123 only identify the first confirmed solo. This may be later than the handover.

Choose **Scan levels** while live playback is paused. The Mac measures the WAV locally, skips protected intervals and stores a level overview with the timeline. The upper ticks show lead changes. Lower ticks show level checks. Drag to seek. Select **Levels** to inspect a change. The small play button starts four seconds before it and returns to the selected time after eight more seconds. The same preview is available beside lead changes.

The scan compares two seconds on each side at half-second intervals. It looks for changes of at least 5 dB overall or 8 dB in the low end, and short quiet gaps. It measures energy below 130 Hz separately on each channel. The list can include deliberate drops and breaks. The scan makes no model requests. Playback cancels a scan in progress.

**Review with DJ** asks the selected model to investigate the chosen time. The model can read the timeline, check measurements, request permitted audio excerpts and save observations against the listed tracks. Results appear in chat. If a scan is available the DJ also gets nearby level changes. Repeated requests share the decoded timeline during the review. The app verifies recording and timeline identity before reuse. The review uses the DJ budget and cannot operate the decks. Resuming playback stops it.

In **Activity → Set reviews**, select **Review past sets** to work through the current library, newest first. The counter shows how many transitions have listening reports or listener feedback about both tracks. Each request covers up to eight transitions. **Pause** stops the review. Select **Review past sets** again to continue from the last saved batch. Opening the app only counts the backlog.

**Review new mixes automatically** is on by default. The DJ reviews new transitions after eight handovers or when playback stops or pauses. The review waits for spare time and yields to requests and queue refills. It shares the DJ budget. With request-based access, approve research in chat. Local-only playback sends no requests.

The model gets saved text, track credits and any matching deck, loop and stem cues. Older sets can have a transition log without a cue sheet. These automatic and backlog reviews send no audio. An audition may differ from the version that played. The model can recommend a track order, save a caution or an arrangement, or skip the item. Existing recommendations stay intact. Activity shows what was saved. A replay makes that direction eligible again.

## Find and compare prepared stems

In build 124, **Settings → Music source → Index musical passages** shows how many tracks have searchable stems. Ask the DJ to “find a two-bar piano phrase around 125 BPM, compare a few and try one over this track.” The DJ chooses whether to use a result.

`layer_sources` with a `stem` searches existing full-track separations. Omit `stem` to use the original tool and sample search, or supply known `ids` alone to list available versions. A new search can use these arguments.

```json
{"stem":"piano","bars":2,"bpm":125,"genre":"house","limit":6}
```

- Supply 1, 2, 4, 8 or 16 bars. The default is two bars. Optional filters include title or artist in `query`, genre and exact key. The track's key can differ from the key of a phrase.
- Each page checks six tracks by default, up to twelve. With `bpm`, the search checks nearby tempos first. Use `next_offset` as the next `offset` even if a page has no suitable windows. To see up to three separate phrases within a known track, supply its ID in `ids`.
- The Mac measures the requested channel in 100 ms intervals. It caches the levels locally and checks the file version before reuse. Protected ranges are omitted. A search starts no separation job and sends no audio.
- Each result includes the version (`stem_set`), the bar boundary (`cue_seconds`), end time, first active time, level and activity percentage. For a loop use the bar boundary. For a single sound, check the attack near `first_active_s`. Activity measures energy. It can include other instruments that leaked into the stem.
- With a target tempo and a stored grid, the search applies the deck's ±6% speed and 25 ms beat timing limits. A result marked `estimated BPM` has no verified grid. The live player still checks the final cue and speed.

`compare_stems` accepts a shared track and time or a different `id` and `start_seconds` for each choice. Reuse the IDs, versions and cue times from the search. Each isolation estimate uses the corresponding original mix at that same time.

```json
{"seconds":3,"choices":[{"id":"A","stem":"piano","stem_set":"version-A","start_seconds":32},{"id":"B","stem":"piano","stem_set":"version-B","start_seconds":96}]}
```

The default returns measurements. With audio access, adding `"listen":true` sends one level-matched preview in the requested order. The example uses six seconds of clip allowance. Each part plays at its original speed. Rehearse the arrangement to hear it at the intended tempo.

## Optional stem separation

Expand **Settings → Music source → Stem storage** for space used in the optional separator cache. The counts include complete sets at the current model revisions. The space total also includes older versions and incomplete files. Select **Refresh** during a batch upgrade.

The Mac can create four aligned stems with a local installation of Demucs-MLX. The app works without it. For a song such as `Orbit.wav`, you can also provide `Orbit.stems/` alongside the track with vocals.wav, instruments.wav, drums.wav and bass.wav. The folder scanner skips those directories.

The tested worker uses Apple Silicon, macOS 15 or later, Python 3.12 and Demucs-MLX 1.4.6. Use **Settings → Music source → Demucs → Choose installation** to select the prepared runtime folder. Alternatively put it in `~/Library/Application Support/DJ Harness/Demucs` or set the `DJ_HARNESS_DEMUCS` environment variable to its absolute path when launching the executable. Select a trusted installation. The worker runs its Python interpreter.

    Demucs/
      python/bin/python3
      model/htdemucs.safetensors
      model/htdemucs_config.json

The tested Python environment also contained mlx 0.31.2, mlx-metal 0.31.2, mlx-audio-io 1.3.11, mlx-spectro 0.2.4, numpy 2.5.3, scipy 1.17.1, packaging 26.3 and tqdm 4.70.0. Supply the HTDemucs model in the MLX format. Check the two expected file digests in [DemucsWorker.py](Sources/RadioBackend/DemucsWorker.py). A plain PyTorch checkpoint or a command on the shell search path is insufficient. The app does not download an interpreter or weights during playback.

To test an installation, run the build with the environment variable set. The self-test creates four stems from generated audio and checks their frame counts. The worker also checks that the sum of all four stems reproduces the input. If the installation is absent, the DJ can still play complete tracks and precomputed stems.

When the DJ requests stems, [RadioStems](Sources/FourFourRadio/Studio/RadioStems.swift) runs one job at a time. Playback continues while the worker prepares the files. The app publishes the result only after validation and reuses it for an unchanged track. Quit the app before clearing `~/Library/Caches/DJ Harness/Stems` to reclaim space.

### Alternative separators on Apple Silicon

Build 129 limits the DJ to eight outstanding jobs, including the one running. In **Settings → Stem processing and storage**, choose **Local separation per hour**. The default is 15 minutes. Choose Off to use cached stems only. The allowance covers station jobs, including failed attempts and time waiting for the cache lock. The separate Stem Upgrade app and model spending have their own controls.

The optional worker runs under a macOS sandbox with no network access. It reads the staged audio, its code, the runtime and model files. It writes to a temporary job directory. If macOS cannot start the sandbox, separation stops. The installer uses a network connection to download the pinned packages and models. Python runtime and build dependencies have separate version and hash lists in `Scripts/separation-requirements.txt` and `Scripts/separation-build.txt`. Install `uv` and CMake before setting up a new environment.

Install the optional workers with `sh Scripts/install-separation.sh` from the project root. The script uses `uv` to create a separate Python 3.12 environment under `~/Library/Application Support/DJ Harness/Separation/v1`. Allow about 12 GB for the environment and model files. To install a subset, append the model names separated by spaces. Relaunch the app after installation. The [installer](Scripts/install-separation.sh) pins each model revision and verifies the BS-RoFormer checkpoint before conversion. The source licence does not grant rights to the third-party model files. The [BS-RoFormer SW model card](https://huggingface.co/enerjazzer/BS-ROFO-SW-Fixed) lists the weight licence as unknown. The [MLX package notices](https://huggingface.co/ssmall256/mlx-audio-separator/blob/main/THIRD_PARTY_NOTICES.md) confirm that the installer’s checkpoint matches those weights. Check the rights separately before redistribution or commercial use.

| `model` in `request_stems` | Available `stem` values | Source |
| --- | --- | --- |
| `htdemucs_ft` | vocals, drums, bass, instruments | [HTDemucs FT](https://huggingface.co/iky1e/demucs-mlx) |
| `mel_roformer` | vocals, instrumental (original minus vocals) | [Mel-Band RoFormer](https://huggingface.co/mlx-community/mel-roformer-zfturbo-vocals-v1-mlx) |
| `bs_roformer` | vocals, drums, bass, guitar, piano, other, instruments (guitar + piano + other) | [BS-Roformer-SW](https://github.com/nomadkaraoke/python-audio-separator/releases/tag/model-configs) |
| `sam_audio` | target (mono, duplicated to stereo) | [SAM Audio Large FP16](https://huggingface.co/mlx-community/sam-audio-large-fp16) with [T5](https://huggingface.co/t5-base) |

Omit `model` to prepare the preferred full separation, BS-RoFormer when installed. DJ Harness uses a complete BS-RoFormer set first, then a full HTDemucs FT set, then the original stems. An explicit choice overrides that order. Request `model` = `original` to prepare the original Demucs version, or set `stem_set` to `original` to play or compare it. A saved pad or rehearsed score retains its selected files. The DJ receives `preferred_separator` and `separation_models`. Use the tools with analysed mix points enabled. For example, to compare two vocal extractions, request the same window twice.

```json
{"id":"track-id","model":"htdemucs_ft","start_seconds":40,"seconds":8}
{"id":"track-id","model":"mel_roformer","start_seconds":40,"seconds":8}
```

The first three models can process a full recording if both times are omitted. SAM Audio needs a 0.1–24 second window and a short `target` description such as “the muted trumpet behind the voice”. Repeat a request with `check_only:true` to check progress. Use `layer_sources` with `ids` to see completed versions. In `compare_stems`, substitute the returned keys for A and B.

```json
{"id":"track-id","start_seconds":42,"seconds":3,"choices":[{"stem":"full"},{"stem":"vocals","stem_set":"A"},{"stem":"vocals","stem_set":"B"}],"listen":true}
```

The response gives the levels and order of each choice. Only `listen:true` sends the comparison audio to an audio-capable model. These three choices use nine seconds of the existing clip allowance. A comparison accepts 2–6 choices of 0.1–8 seconds each. The player adjusts the level of the preview and limits the boost to 4×. The stored stems keep their original levels.

Use the chosen `stem_set` and `stem` together in `sample_bank` or a `compose_passage` part. On HTDemucs FT and BS-RoFormer, use `stem_set` with `stem_moves` for independent automation of the four main parts. Rehearse the arrangement to check the result in the mix. Times refer to the original recording, including for short windows.

The [worker](Scripts/SeparateAudio.py) runs locally with the model hub offline. Separate caches under `~/Library/Caches/DJ Harness/Separations/v1` distinguish the source file, model revision, time range and description. An unavailable version never falls back to a different stem. Removing a cached version also removes the source for saved pads that use it. Recreate it by repeating the original request.

### Upgrade older stems

Build `Stem Upgrade.app` with `sh Scripts/build-stem-upgrade.sh`. It matches the original 4/4, 4/4 radio and DJ Harness caches against the local library index. Choose FT or BS-RoFormer and click Start. The utility reads the source recordings again. It leaves older versions and the library intact. Pause after a track, or quit and resume later. Each scan skips existing results. A source that is offline or no longer matches its fingerprint is skipped.

DJ Harness automatically prepares an upgrade when the current or next track already has an older Demucs or HPSS cache. This also applies when making a new sample from the default stems. Without a ready upgrade the legacy files remain playable. Both apps share a writer lock. The versioned cache has a 256 GB budget, separate from the old caches. At capacity the batch stops without deleting audio. See `~/Library/Application Support/DJ Harness/Separation/v1/upgrade.log` for progress and failures.

## Follow a request through the code

```mermaid
flowchart TD
  chat[Chat and playback controls] --> station[Station]
  station --> director[Director]
  director <--> provider[Selected model]
  director <--> library[Catalog and music memory]
  director <--> preview[Local audition renderer]
  director -->|Track IDs and musical instructions| station
  station --> queue[Queue and passage scheduler]
  queue --> decks[Four decks and sampler]
  decks --> effects[EQ, effects and sidechain]
  effects --> output[Presented audio]
  output --> mac[Mac output device]
  output --> record[Optional WAV recording]
  output -->|Played cues and timing| station
```

Start with [Station](Sources/FourFourRadio/Station/Station.swift). It owns the current request, queued records, playback state and permission decisions. When a listener changes direction, Station cancels obsolete work and checks that each result still belongs to the current request.

[DJTurn](Sources/FourFourRadio/Director/DJTurn.swift) contains the DJ brief. [Director](Sources/FourFourRadio/Director/Director.swift) starts a new [selection session](Sources/FourFourRadio/Director/SelectionSession.swift) per turn. [SelectionPrompt](Sources/FourFourRadio/Director/SelectionPrompt.swift) adds the playback and library context. [SelectionLoop](Sources/FourFourRadio/Director/SelectionLoop.swift) handles model replies and [SelectionDispatch](Sources/FourFourRadio/Director/SelectionDispatch.swift) routes tool calls. [ToolCatalog](Sources/FourFourRadio/Director/ToolCatalog.swift) builds the tool list for that turn. Availability depends on model capabilities, settings and the current state of playback. For example, a model can request an audio preview only when the active connection accepts audio and has an allowance.

[LibrarySearch](Sources/FourFourRadio/Library/LibrarySearch.swift) ranks local candidates. [TrackInspection](Sources/FourFourRadio/Library/TrackInspection.swift) can reuse existing local measurements or measure a recording on demand. [MusicMemory](Sources/FourFourRadio/Library/MusicMemory.swift) stores notes, relationships and previous mixes in a local SQLite database per library. A change of model keeps that library's notes.

[MixIntent](Sources/FourFourRadio/Director/MixIntent.swift) describes the model's entry and exit preferences. [RadioMixPoints](Sources/FourFourRadio/Audio/RadioMixPoints.swift) prepares the tracks. [RadioMixPlacement](Sources/RadioBackend/Planner/RadioMixPlacement.swift) adapts the 4/4 placement engine to the two records. It checks the proposed length, tempo ratio, beat drift and any passages the listener wants to protect. It can reuse a matching local 4/4 analysis record. If none exists, it analyses the file itself. [VerifiedMix](Sources/FourFourRadio/Audio/VerifiedMix.swift) checks timing and bounds corrections. [TransitionAudition](Sources/FourFourRadio/Audio/TransitionAudition.swift) prepares a preview so the DJ can revise its plan.

For a more complex arrangement, follow [PassageTools](Sources/FourFourRadio/Studio/PassageTools.swift) through [DeckPassage](Sources/FourFourRadio/Studio/DeckPassage.swift) to [PassagePlayer](Sources/FourFourRadio/Studio/PassagePlayer.swift). The player resolves track IDs, checks timing and applies moves on the music clock. [Output](Sources/FourFourRadio/Audio/Output.swift) feeds the selected device. Recording and the played-set log follow presented audio, so a queued record alone never earns a place in the set notes.

## Privacy and costs

**Activity → Chat usage** separates estimated input, output, cache read and cache write costs. Unpriced replies have a count, with no assumed dollar amount. New Chat clears this display and keeps the rolling hourly budget. Expand a task to see model response time and its largest tool results. For metered requests the app can encode tables once with column names and omit unchanged deck fields. The model can use `read_result` with a `local_result` number for the original JSON during the same turn. The local buffer holds up to 48 reports or 2 MB. Text size reduction is independent of provider billing.

Activity shows the elapsed time from the listener’s request to the first buffer the device reported playing and to completion of the plan. Either can happen first. **Chat usage** estimates the cost per hour of music after one minute of playback. It counts completed master frames once, even when several decks play together. Planning and research add to the cost. Pauses and auditions do not add playback time. The estimate starts with the first tracked session on build 121 and is unavailable for sessions with unpriced replies. The hourly spending limit still uses clock time.

For metered calls, a repeated `inspect_region`, `find_passages` or `layer_sources` can return `identical_to_local_result`. The tool ran again and its complete JSON matched a numbered result already in the model’s context. Use `read_result` to retrieve it. A fresh context starts with full reports.

The model connection can transmit your messages, catalog information, selected music notes and permitted audio excerpts. Web research can send queries to a provider. Review the settings before using a private collection. The database key stays on the Mac. The model receives tool results and cannot submit SQL to rekordbox.

The hourly meter estimates the cost of model calls with known prices. A request in progress can exceed an estimate. For other connections, check the request allowance and the provider's own limits. Use local playback if you want to avoid model calls.

DJ Harness keeps its own preferences, recordings and Keychain entries. Music memory lives under `~/Library/Application Support/DJ Harness/Music Memory`. Recordings and exported set notes go in separate DJ Harness folders under Music.

## Tests

```sh
export DYLD_FRAMEWORK_PATH=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
swift test --disable-xctest --no-parallel
```

The tests use simulated model responses and generated audio. Some tests need access to Mac audio and graphics services. The optional [four-deck render](Tests/FourFourRadioTests/PassageTests.swift) takes four comma-separated track IDs in `RADIO_PASSAGE_CHECK` and an XML export path in `RADIO_LIBRARY_XML`. Use four long recordings with beat grids. A successful render checks timing, levels and routing. Musical judgement still requires listening.

## License

[MIT](LICENSE) covers the author's code and documentation. See [NOTICE](NOTICE) for dependency notices. The source package includes the SQLCipher dependency and its [license](Vendor/SQLCipher/LICENSE.txt). Supply your own music and model access.
