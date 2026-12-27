# DJ Harness

DJ Harness is a Mac app that lets a language model play a DJ set from your music library. Ask for a sound, change direction mid-set, or ask why a record is playing.

The model can search the library, listen to excerpts, rehearse a blend and change the arrangement before you hear it. The Mac keeps time and renders four decks, a sampler and effects. The music keeps playing while the model considers the next transition.

To see how it works, start with the [DJ brief](Sources/FourFourRadio/Director/DJTurn.swift), the [tools the model can call](Sources/FourFourRadio/Director/ToolCatalog.swift) or the [architecture diagram](#follow-a-request-through-the-code).

The [technical reference for build 112](Documentation/TechnicalReference.md) covers the model API, playback engine and storage. It includes the tool schemas and a two-deck example with the calls and results from a local test.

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

With **Use analysed mix points** enabled, the DJ can build a pattern from local cuts, drum stems and original sounds, hear a rehearsal where audio is enabled, and revise individual lanes. A pattern plays on channel 5 alongside all four music decks. The [groovebox reference](Documentation/Groovebox.md) gives the tool calls, limits and examples for build 113.

## Inspect and compare transitions

With **Use analysed mix points** on, the DJ can try different versions without changing the queue. Each tool is optional. The app does not score the versions or choose a winner.

- `inspect_region` maps up to 64 bars of a known recording. It reports the source times, changes in level and low end, estimated attacks, dominant pitch class, possible loops and available vocal evidence. Set `group_bars` to 1, 2, 4 or 8. When the file has no reliable grid, the result identifies the estimate. Missing voice data means unknown.
- `compose_passage` accepts `stem_moves` on any record part, including the lead. This needs four aligned stems. The deck display shows the gain percentages for drums (D), bass (B), vocals (V) and instruments (I). E and R mark echo and reverb sends. Set two moves on the same stem to define a ramp. For example, gain 1 at beat 12 and gain 0 at beat 16 fades the drums over four beats. A revision replaces that part’s stem moves. An empty list clears them.
- `compare_transitions` renders two to four variants on the Mac. It measures a window of 1–12 seconds in each. Supply a pair of track IDs and alternative mix settings, or a passage ID, beat and optional edits for each version. Use the same offset or passage beat to compare the same moment. Results include output levels, bass overlap and, when evidence permits, vocal overlap and attack timing. Two attacks can be intentional. The measurements cannot tell whether a transition sounds good.

The model receives text results. It can select a version using `use_auditions` or `use_passages`. When audio access is available, it can request just the excerpt it wants to hear with `audition_transition` or `rehearse_passage`. Only that separate listening request uses the clip allowance.

## Search, perform and recall

**Settings → Music source → Index musical passages** starts on by default. A background task checks existing results first, then measures one local recording at a time. Pause it to keep using the existing results. Re-sync after changing files, grids or stems, or after new mix point analysis becomes available. The app skips network volumes and cloud placeholders. Measurements stay in the library cache. A song needs at least two complete bars for a result.

- `find_passages` returns one best window per matching recording. Choose 2, 4, 8 or 16 bars. Windows start every two bars. For example, `{"kind":"percussion","bars":8}` favours attacks with little bass. `{"kind":"sustained","chord":"minor","bars":2}` checks for three simultaneous pitch classes. `rhythm` compares attack positions in two bars with a reference ID and time. `build` looks for rising levels. `isolated_vocal` needs voice evidence, few attacks and little bass. These estimates can miss a vocal, mistake harmonics for a chord or count a drum fill as a build. Check the timing source and listen before relying on a match.
- `deck_status` gives the active score and the beat the engine is rendering. This beat can be ahead of playback. `revise_passage` can change a running arrangement at a future whole beat. For example, `{"passage":"live-id","at_beat":24,"edits":[{"part":2,"end":48},{"part":1,"move":{"beat":32,"low":0}}]}` extends part 2 to beat 48 and sets the low band of part 1 to zero by beat 32. The last lead must cover the whole passage. Use `add_parts` for new layers. To return to the current lead, use `exit_beats` alone with the ID and start beat. The fade must finish before the next lead change. Use `shape_delay` to change feedback on an echo that is already playing. The engine accepts one pending edit. A late request leaves the original score playing. Check the receipt to distinguish an accepted edit from a played edit.
- On sampler channel 5, `{"beat":0,"pitch":5,"duration_beats":2}` plays the complete cut five semitones higher over two beats. Use `keep_duration:true` instead of `duration_beats` to hold the original duration. The permitted range is half to twice the cut length. A gate can still shorten a hit. `preserve_formants:true` estimates vocal cycles for solo voices. Results vary on noisy vocals and chords. Without these options pitch changes speed.
- `review_performance` reports the recent master bounds and completed recordings. The recent buffer contains up to 128 beats. Recording starts only when the listener chooses Record. For WAV files made in the default recordings folder from build 111 onwards, the app keeps a local timeline of deck changes and control snapshots. Pass a recording ID alone for its timeline. Request 1–12 seconds with an optional start time, a passage ID and beat, or an audition ID and offset. For the last played passage, supply its ID and beat without a start time to align the two clips automatically. To compare another passage, supply `start_seconds` on the master clock. A report includes up to 12 control changes, sampled across the requested interval. Measurements use the master before speaker volume. The sample difference depends on alignment and sample rate conversion. It cannot verify what a speaker reproduced. Only `listen:true` requests an audio upload and spends clip seconds. The separate automatic set review uses text.
- `repertoire` keeps named items for this library across new chats, sets and models. Save a passage, an audition ID or a sample key. Add the sample tempo to store estimated groove hits. Search by title, credits or notes. Annotate listener feedback and ideas for adapting an item. Recall prepares the item for editing or rehearsal. It does not queue it. The library must still contain the original files. Saving a master cut stores up to eight seconds of audio locally and keeps the IDs of its source tracks. Other items keep source references and control settings.

## Review past sets

In **Activity → Set reviews**, select **Review past sets** to work through the current library, newest first. The counter shows how many transitions have listening reports or listener feedback about both tracks. Each request covers up to eight transitions. **Pause** stops the review. Select **Review past sets** again to continue from the last saved batch. Opening the app only counts the backlog.

**Review new mixes automatically** is on by default. The DJ reviews new transitions after eight handovers or when playback stops or pauses. The review waits for spare time and yields to requests and queue refills. It shares the DJ budget. With request-based access, approve research in chat. Local-only playback sends no requests.

The model gets saved text, track credits and any matching deck, loop and stem cues. Older sets can have a transition log without a cue sheet. Review sends no audio. An audition may differ from the version that played. The model can recommend a track order, save a caution or an arrangement, or skip the item. Existing recommendations stay intact. Activity shows what was saved. A replay makes that direction eligible again.

## Optional stem separation

The Mac can create four aligned stems with a local installation of Demucs-MLX. The app works without it. For a song such as `Orbit.wav`, you can also provide `Orbit.stems/` alongside the track with vocals.wav, instruments.wav, drums.wav and bass.wav. The folder scanner skips those directories.

The tested worker uses Apple Silicon, macOS 15 or later, Python 3.12 and Demucs-MLX 1.4.6. Use **Settings → Music source → Demucs → Choose installation** to select the prepared runtime folder. Alternatively put it in `~/Library/Application Support/DJ Harness/Demucs` or set the `DJ_HARNESS_DEMUCS` environment variable to its absolute path when launching the executable. Select a trusted installation. The worker runs its Python interpreter.

    Demucs/
      python/bin/python3
      model/htdemucs.safetensors
      model/htdemucs_config.json

The tested Python environment also contained mlx 0.31.2, mlx-metal 0.31.2, mlx-audio-io 1.3.11, mlx-spectro 0.2.4, numpy 2.5.3, scipy 1.17.1, packaging 26.3 and tqdm 4.70.0. Supply the HTDemucs model in the MLX format. Check the two expected file digests in [DemucsWorker.py](Sources/RadioBackend/DemucsWorker.py). A plain PyTorch checkpoint or a command on the shell search path is insufficient. The project includes neither an interpreter nor model weights. It never downloads them.

To test an installation, run the build with the environment variable set. The self-test creates four stems from generated audio and checks their frame counts. The worker also checks that the sum of all four stems reproduces the input. If the installation is absent, the DJ can still play complete tracks and precomputed stems.

When the DJ requests stems, [RadioStems](Sources/FourFourRadio/Studio/RadioStems.swift) runs one job at a time. Playback continues while the worker prepares the files. The app publishes the result only after validation and reuses it for an unchanged track. Quit the app before clearing `~/Library/Caches/DJ Harness/Stems` to reclaim space.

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

[DJTurn](Sources/FourFourRadio/Director/DJTurn.swift) contains the DJ brief. [Director](Sources/FourFourRadio/Director/Director.swift) adds the current situation and handles each round of tool calls. [ToolCatalog](Sources/FourFourRadio/Director/ToolCatalog.swift) builds the tool list for that turn. Availability depends on model capabilities, settings and the current state of playback. For example, a model can request an audio preview only when the active connection accepts audio and has an allowance.

[LibrarySearch](Sources/FourFourRadio/Library/LibrarySearch.swift) ranks local candidates. [TrackInspection](Sources/FourFourRadio/Library/TrackInspection.swift) can reuse existing local measurements or measure a recording on demand. [MusicMemory](Sources/FourFourRadio/Library/MusicMemory.swift) stores notes, relationships and previous mixes in a local SQLite database per library. A change of model keeps that library's notes.

[MixIntent](Sources/FourFourRadio/Director/MixIntent.swift) describes the model's entry and exit preferences. [RadioMixPoints](Sources/FourFourRadio/Audio/RadioMixPoints.swift) prepares the tracks. [RadioMixPlacement](Sources/RadioBackend/Planner/RadioMixPlacement.swift) adapts the 4/4 placement engine to the two records. It checks the proposed length, tempo ratio, beat drift and any passages the listener wants to protect. It can reuse a matching local 4/4 analysis record. If none exists, it analyses the file itself. [VerifiedMix](Sources/FourFourRadio/Audio/VerifiedMix.swift) checks timing and bounds corrections. [TransitionAudition](Sources/FourFourRadio/Audio/TransitionAudition.swift) prepares a preview so the DJ can revise its plan.

For a more complex arrangement, follow [PassageTools](Sources/FourFourRadio/Studio/PassageTools.swift) through [DeckPassage](Sources/FourFourRadio/Studio/DeckPassage.swift) to [PassagePlayer](Sources/FourFourRadio/Studio/PassagePlayer.swift). The player resolves track IDs, checks timing and applies moves on the music clock. [Output](Sources/FourFourRadio/Audio/Output.swift) feeds the selected device. Recording and the played-set log follow presented audio, so a queued record alone never earns a place in the set notes.

## Privacy and costs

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
