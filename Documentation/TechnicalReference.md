# DJ Harness technical reference

**Standalone Mac app, version 1.0, build 140**

The [reference test](../Tests/FourFourRadioTests/ReferenceTests.swift) exports the tool definitions and example brief from the app.

DJ Harness lets a language model select recordings, rehearse transitions and control a live mix. The application runs on the Mac. The model calls named functions with JSON arguments. Swift code resolves track IDs, checks each request and renders the audio locally. A model response never has to arrive on a particular audio frame.

## System boundaries

![Control and audio paths](architecture.svg)

The application has one Swift package product, `DJHarness`. Its executable target is `FourFourRadio`. That older name also appears in source paths and test imports. This edition excludes the remote listening relay. It starts no HTTP or MCP server. The tool names in this manual belong to the conversation between the app and its selected model.

| Component | Responsibility |
| --- | --- |
| Station | Owns the chat, current library, queue requests, budget and visible playback state on the main actor. |
| Director | Builds each model request, processes tool calls and returns a selection or a reply. |
| Audio and Studio | Prepare and schedule music, render stereo samples and track which buffers reached the output. |
| RadioBackend | Supplies the mix planner, analysis, stem worker interface and recording support. |
| RadioDatabase | Reads a local rekordbox database through the bundled SQLCipher dependency. |

Source — [Package.swift](../Package.swift), [Station](../Sources/FourFourRadio/Station/Station.swift), [Director](../Sources/FourFourRadio/Director/Director.swift), [Output](../Sources/FourFourRadio/Audio/Output.swift).

## Contents

- [1. From a listener request to playback](#1-from-a-listener-request-to-playback)
- [2. Model API and prompt construction](#2-model-api-and-prompt-construction)

**Library and selection**

- [3. Library search and musical relationships](#3-library-search-and-musical-relationships)
- [4. Local audio analysis](#4-local-audio-analysis)
- [5. Queue changes and mix points](#5-queue-changes-and-mix-points)

**Mixing and scheduling**

- [6. Pair rehearsal and selection](#6-pair-rehearsal-and-selection)
- [7. Passage timing and deck allocation](#7-passage-timing-and-deck-allocation)
- [8. Worked example with two decks](#8-worked-example-with-two-decks)
- [9. Scheduling and live changes](#9-scheduling-and-live-changes)
- [10. Channel controls, delay and ducking](#10-channel-controls-delay-and-ducking)
- [11. Stems, loops and the sampler](#11-stems-loops-and-the-sampler)

**Output and storage**

- [12. Audio rendering and device output](#12-audio-rendering-and-device-output)
- [13. Recording and performance review](#13-recording-and-performance-review)
- [14. Memory and saved arrangements](#14-memory-and-saved-arrangements)

**Operation and development**

- [15. Research, clips and cost controls](#15-research-clips-and-cost-controls)
- [16. Build, test and extend](#16-build-test-and-extend)
  - [Optional stem separation](#optional-stem-separation) · [Model choices](#alternative-separators-on-apple-silicon) · [Upgrade older stems](#upgrade-older-stems)
- [17. Fault isolation](#17-fault-isolation)

**API reference**

- [18. Tool index for library and turn control](#18-tool-index-for-library-and-turn-control)
- [19. Tool index for mixing and listening](#19-tool-index-for-mixing-and-listening)
- [20. Provider messages and results](#20-provider-messages-and-results)
- [21. Swift interfaces and state ownership](#21-swift-interfaces-and-state-ownership)

**Deck display and signal routing**

- [22. Deck display and stem levels](#22-deck-display-and-stem-levels)
- [23. Stem mixing and the shared delay](#23-stem-mixing-and-the-shared-delay)

## 1. From a listener request to playback

A **turn** starts with a listener message, a queue refill or a scheduled visit. It may take several provider requests to finish. A **passage** is a timed arrangement of deck parts. One passage can continue through several turns.

### Request path

1. `Station.send` accepts the listener’s text. `Station.plan` takes a snapshot of the catalog, recent plays, current play ID, queue, seek token and passage reservations. It constructs a `DJTurn` with callbacks for the operations available in this session.
2. `Director.select` starts one [SelectionSession](../Sources/FourFourRadio/Director/SelectionSession.swift) per turn. [SelectionPrompt](../Sources/FourFourRadio/Director/SelectionPrompt.swift) assembles the brief and context. [SelectionBudget](../Sources/FourFourRadio/Director/SelectionBudget.swift) handles approvals, spending and request limits. [SelectionLoop](../Sources/FourFourRadio/Director/SelectionLoop.swift) calls [SelectionRequest](../Sources/FourFourRadio/Director/SelectionRequest.swift) for each exchange. [SelectionDispatch](../Sources/FourFourRadio/Director/SelectionDispatch.swift) checks the allowed tools and routes calls in reply order. [SelectionPlayback](../Sources/FourFourRadio/Director/SelectionPlayback.swift) validates timing, delivered auditions and passage conflicts before a choice is returned.
3. The director dispatches the calls, tracks which IDs it offered to the model, and returns the results with their call IDs. A tool that needs a previous result must wait for it. A clip requested in one call reaches the model in a subsequent request.
4. `choose_tracks` returns a proposed queue change. `reply` normally keeps the queue. Either can carry timing instructions. Some calls, including `save_note` and `schedule_passage`, take effect during the turn.
5. `DirectedQueue` reconciles the proposal with current playback. `Output` checks again on its producer queue. Device progress subsequently updates the visible playhead and played-set log.

### A late answer

Suppose the model requests an immediate switch from A to C. While it was working, A started mixing into B. The immediate switch requires the original play ID, an unpaused station and an empty mix state. With the blend underway, the queue protects B and can schedule C after it.

The same recording can play twice. Its library ID stays the same. Its `playID` changes. Code that checks only the track ID can apply a late action to the wrong performance.

Source — [DJTurn](../Sources/FourFourRadio/Director/DJTurn.swift), [DirectedQueue](../Sources/FourFourRadio/Station/DirectedQueue.swift), [Selection](../Sources/FourFourRadio/Director/Selection.swift).

## 2. Model API and prompt construction

`Director.tools` assembles the available functions for each request. Opening a new set and reviewing a saved recording have their own configurations. Provider web search is separate. The application may narrow the list while it waits for a search or a final selection.

| Connection | Request and result format |
| --- | --- |
| OpenAI API key | Function definitions use `parameters`. A `function_call` carries a JSON string in `arguments`. Return `function_call_output` with the same `call_id` and a string in `output`. |
| OpenAI account | The request groups functions in the `radio` namespace. The dispatcher accepts the corresponding qualified names. |
| Anthropic | Definitions use `input_schema`. A `tool_use` block carries an `input` object. Return a `tool_result` block with the matching `tool_use_id` and `content`. |

### Prompt and state

[DJBrief](../Sources/FourFourRadio/Director/DJBrief.swift) sets the musical priorities and the operating rules for the current turn. Opening, live scheduling, listening, memory and feedback instructions depend on the available capabilities and the type of request. The DJ chooses which tools to use. The catalog, listener requests, saved notes and tool results supply data. A new turn can use another provider without importing the previous provider’s signed response blocks.

On the Astra API-key path, `AstraPrompt` puts the brief in a developer message. It separates collection data, set context and changing playback state into user messages. Explicit cache boundaries precede the changing state. Large track tables can use `columns` and positional `rows`. Decode each cell against the corresponding column name.

A long result may include `local_result`. With hourly metering, use `read_result` with `result` to retrieve the original JSON in that turn. An identical read can refer back to the earlier result. After a context change the director sends the data again. The local store holds at most 48 results and 2 MB.

Every offered function includes its description and parameters. For extra detail the DJ can call [tool_help](../Sources/FourFourRadio/Director/DJToolHelp.swift) with up to four names, for example `{"tools":["sample_bank","groovebox"]}`. The Mac returns usage notes and examples where available, or the function description for simpler tools. The lookup costs no clip seconds and has no playback effects. Its result uses context on the next model call. The DJ can request it alongside independent work or call a tool directly.

### Validation

Check the offered schema before sending a call. Omit unused optional fields. A tool result can be JSON or a short error string. Check for a usable ID before continuing. For example, an invalid audition selection can return a correction in the same provider format. Correct the ID on the next round.

The [example DJ brief](example-brief.txt) came from a simulated listener turn with hourly spending enabled. The [tool definitions](tool-schemas.json) show the expanded listener configuration with request grants. The two modes differ in how the model requests more work.

Source — [ToolCatalog](../Sources/FourFourRadio/Director/ToolCatalog.swift), [AstraPrompt](../Sources/FourFourRadio/Director/AstraPrompt.swift), [ProviderRequest](../Sources/FourFourRadio/Providers/ProviderRequest.swift).

## 3. Library search and musical relationships

`Catalog` groups playable recordings, a lookup by track ID, the sound index, the passage index and a graph of relationships. Folder scans, rekordbox XML and the database reader all produce this structure. Treat IDs as opaque and local to the selected library. Different edits of a song can have the same title.

| Function | How to use its result |
| --- | --- |
| `browse_library` | Count actual values for a field such as label or playlist. Use the returned names as filters. |
| `list_tracks` | Request compact columns. The default page holds 200 rows. Follow `next_offset` while keeping the filters fixed. |
| `search_library` | Rank eligible recordings before paging. Request 1–30 results. Use `prefer` or `target_bpm` to influence ranking. |
| `inspect_tracks` | Inspect up to four known recordings in a playback turn. Check the version, measurements and available analysis. |
| `explore_connections` | Supply `seed_id`. Each candidate includes `links` that explain the relationship. |

### Reuse a set of search results

Call `list_tracks` with the following arguments. The named set includes every match before paging.

```json
{"genre":["House","Deep House"],"year_min":2020,
 "count_only":true,"save_as":"recent-house"}
```

Then call `search_library` to rank that set.

```json
{"within":["recent-house"],"target_bpm":124,
 "sound":{"energy":0.6,"vocal_fraction":0.1},"limit":8}
```

An array matches any value in that field. Separate fields must all match. `within` intersects sets. `without` subtracts them. A saved set holds IDs. Each lookup checks eligibility again.

Graph routes include `related` for shared credits and tags, `sound` for acoustic similarity, `detour` for other genres, `notebook` for saved directions and `explore` for combined evidence. A recommendation from A to B does not imply a recommendation from B to A.

Source — [Catalog](../Sources/FourFourRadio/Library/Catalog.swift), [LibrarySearch](../Sources/FourFourRadio/Library/LibrarySearch.swift), [MusicGraph](../Sources/FourFourRadio/Library/MusicGraph.swift), [DJSearchSets](../Sources/FourFourRadio/Director/DJSearchSets.swift).

## 4. Local audio analysis

Whole-track search uses five measured dimensions on a 0–1 scale. They are `energy`, `bass_weight`, `brightness`, `rhythmic_density` and `vocal_fraction`. Use `sound` to request a target profile. Use `sound_min` and `sound_max` to impose limits. Some recordings have no measurements. Missing vocal data gives no evidence of silence.

### Search within recordings

`find_passages` searches windows of 2, 4, 8 or 16 bars. The index stores two-bar rows. The search combines adjacent rows and returns the best qualifying window per recording. A section that starts one bar later can therefore be a better musical cue than the returned boundary.

```json
{"kind":"percussion","bars":8,"min_bpm":120,"max_bpm":128}
```

Passage search uses `min_bpm` and `max_bpm`. Track search uses `bpm_min` and `bpm_max`. Other passage kinds are `any`, `sustained`, `isolated_vocal`, `build` and `rhythm`. The last compares the distribution of attacks against `reference_id` at `reference_seconds`.

Call `inspect_region` on a known ID to check the candidate. Choose a one-based `start_bar` or a source time in `start_seconds`. Request up to 64 bars grouped by 1, 2, 4 or 8. Check the timing basis. A two-second estimate carries less information than a measured downbeat.

### Index maintenance

The background scan loads cached records first. It processes available local files individually and skips cloud placeholders and network volumes. Compare `indexed_tracks` with `library_tracks` to see coverage. Pausing retains completed results. Re-sync after a grid, stem or mix analysis changes.

The analyzer measures energy in 100 ms bins and estimates bass below 130 Hz. Pitch class votes can suggest a major or minor triad. Harmonics can produce a false match. A source with no vocal evidence cannot satisfy a request for confirmed vocal absence.

Source — [PassageIndex](../Sources/FourFourRadio/Library/PassageIndex.swift), [PassageSearch](../Sources/FourFourRadio/Library/PassageSearch.swift), [RegionAudio](../Sources/FourFourRadio/Library/RegionAudio.swift), [RegionMap](../Sources/FourFourRadio/Library/RegionMap.swift).

## 5. Queue changes and mix points

The player always looks for a suitable phrase for the outgoing track and a cue in the incoming track. If it cannot find a suitable overlap, it can still blend near the end. Studio capture is a separate opt-in recording feature.

`choose_tracks` accepts up to 15 distinct eligible IDs in playing order. Obtain them from the current turn. DJ tools, isolated vocals and similar material normally belong on a layer. Seeing an ID in an archive does not by itself make the track eligible for the queue.

| Field | Effect |
| --- | --- |
| `queue_action` | `replace` updates upcoming tracks. `append` keeps them. A listener turn normally replaces. A refill normally appends. |
| `timing` | `queued` follows the schedule. `now` requests an immediate change on a listener turn. The player checks that the original lead still owns playback. |
| `handovers` | Associate an ID with `automatic`, `cut` or `fade`. |
| `mix_intents` | Replace the complete directions for each supplied ID. Omitted IDs retain their directions. |
| `use_auditions` | Select returned versions for adjacent pairs. Use at most eight IDs and one version per incoming recording. |
| `use_passages` | Schedule up to four prepared arrangements in lead order. Avoid assigning a pair and a passage to the same handover. |

The DJ aims to start within a minute and can keep planning during playback. For an intricate opening, `reserve_opening` takes an eligible track ID as a fallback. A reason requests up to three extra minutes. Only an explicit approval on the Mac extends the three-minute limit for that request. **Play now** starts the reserved track immediately. At the deadline the app starts the reserved track, or stops preparing if none was chosen. An ordinary question does not authorize playback.

While stopped, `start_opening` can start one track, reserve a second with `next_id`, or play a prepared chain with `use_passages`. Choose either `next_id` or `use_passages`. For a prepared chain, `start_at_cue:true` starts at the first arranged cue. The tool can replace a paused set.

With `next_id`, the Mac prepares a backup transition while the DJ works on the opening pair. Check `next_start.opening_reservation.seconds_left` in `deck_status` for the time remaining on the audio render clock. The DJ can schedule an earlier transition. If the turn ends or time runs out without a scheduled mix, the Mac takes over. A short opener may leave no time for a reservation.

Chat messages reach the active DJ turn at the next model request. A message arriving during the final response gets a follow-up turn. Use `/now` followed by a new direction to interrupt the current task. The play, pause and skip controls work directly.

During a live text conversation the DJ can send `post_chat` alongside other tool calls. The player displays one message of up to 400 characters per response. A listener update that arrived before delivery takes priority. A scheduled `chat_cues` line appears when the corresponding beat plays, even while a model request is in progress. A new direction invalidates old cues. Long silences can add a reminder to the next request already scheduled. The reminder never starts a separate model request. The status row tracks the most recent action and time since the last model response, including tool calls.

### Recover a DJ request

If the Mac goes offline, DJ Harness waits for a network connection and tries the interrupted model request once. **Reconnect** lets you try immediately or retry after a timeout, dropped stream or temporary gateway error. Playback continues through the prepared queue. Stop cancels the wait. Sending a new direction while disconnected replaces the interrupted request.

The active session retains completed tool results. Reconnecting does not execute those tools again. An unconfirmed audio upload is omitted from the retry. The DJ can request another listen. Each attempt still uses the current budget or research allowance.

After a relaunch, **Retry request** starts a fresh turn from the saved chat if the last listener request failed before it played or queued music. The app does not restore an in-memory tool session or submit that message automatically.

### Constrain a transition

This example keeps A’s section from 98 to 112 seconds clear, starts its exit no earlier than 120 seconds and requires the mix to finish by 176 seconds. B must enter at or after 16 seconds in its own source.

```json
{"ids":["B"],"queue_action":"replace",
 "mix_intents":[
   {"id":"A","protect":[{"start":98,"end":112}],
    "play_through":120,"exit_before":176,
    "preferred_overlap_bars":16},
   {"id":"B","enter_after":16}]}
```

Use up to four protected ranges per recording. The outgoing track must clear the last protected range before its exit starts. The incoming track must complete its arrival before its first protected range. A preferred overlap of 16 or 32 bars is a request. Check the resolved plan.

Source — [MixIntent](../Sources/FourFourRadio/Director/MixIntent.swift), [RadioMixPoints](../Sources/FourFourRadio/Audio/RadioMixPoints.swift), [RadioMixPlacement](../Sources/RadioBackend/Planner/RadioMixPlacement.swift).

## 6. Pair rehearsal and selection

A pair is an outgoing and an incoming recording. The planner chooses an exit in the first source and an entry in the second. It checks the grid, available time and mix directions. The engine can adjust playback rate while preserving pitch.

| Operation | Result and cost |
| --- | --- |
| `preview_transition` | Estimates placement from available analysis for `from` and `to`. It does not change the queue. |
| `compare_transitions` | Renders two to four alternatives locally. Measures 1–12 seconds per version. Add `listen:true` to request audio when enabled. |
| `audition_transition` | Renders a chosen excerpt and returns a listening clip on a compatible connection. It spends clip seconds. |
| `choose_tracks` or `reply` | Selects the returned version with `use_auditions`. The player checks the pair and available time again. |

### Compare the same four seconds

```json
{"from":"A","to":"B","seconds":4,
 "variants":[
   {"offset_seconds":6,"arrangement":"weave"},
   {"offset_seconds":6,"arrangement":"relay"}]}
```

Use a common `offset_seconds` to isolate the effect of a change. For one audition, `based_on` refers to a version delivered earlier in the same turn. Keep the returned ID. Repeating the settings on a later turn may produce a different result.

`weave` brings in high percussion early. `relay` moves the lead before the drums. `breakaway` leaves a gap in the low end. `blend` uses a gradual exchange. `bass_out` and `bass_in` are fractions of the overlap. The outgoing low end must clear by the time the incoming bass starts to return.

With `"listen":true`, the example uses eight seconds of clip allowance. The Mac matches the RMS levels of the mono previews. The measurements and live mix retain their original levels. If any version fails or cannot provide usable audio, the app withholds the entire group of clips.

A positive rendered timing gap means the incoming attacks are late. An audition can test `advance_ms` between −15 and +15. Check the attacks after processing. Bass EQ can leave a second kick’s attack audible. An active sidechain alone cannot establish that the handover is clean.

Source — [TransitionAudition](../Sources/FourFourRadio/Audio/TransitionAudition.swift), [CompareTransitions](../Sources/FourFourRadio/Studio/CompareTransitions.swift), [MixPerformance](../Sources/FourFourRadio/Audio/MixPerformance.swift).

## 7. Passage timing and deck allocation

`compose_passage` resolves a draft into a score. Each part identifies a source, a deck, a time interval and its controls. `PassagePlayer` renders the score one block at a time. The model supplies the whole arrangement before playback reaches the first cue.

| Coordinate | Origin and unit |
| --- | --- |
| `cue_seconds` | Seconds from the start of the original file, before tempo adjustment. A synced part resolves against a nearby grid beat. |
| `start` and `end` | Whole passage beats. Start is inclusive and end is exclusive. Beat zero is the first lead’s cue. |
| `lead_beat` | Passage beat when this recording becomes the lead for the queue and history. Faders follow their own moves. |
| `moves[].beat` | Absolute passage beat. Fractions are allowed. A move at beat 8 on a part starting at beat 4 occurs four beats into the part. |
| `part` and `deck` | Part numbers count from 1 in the current draft. Deck numbers identify physical channels. A deck can host consecutive parts. |

### Local reactions and reusable techniques

A part's optional `response` runs locally during rehearsal and playback. For example, `{"condition":"kick_conflict","source":2,"gain":0,"ramp_beats":1,"hold_beats":8}` lowers this part when repeated low attacks conflict with deck 2. `drift` compares beat-to-beat changes in attack timing. `vocal_overlap` uses isolated vocals or stem automation on both parts. `energy_drop` can bring up a loop placed at `normal_gain:0`. Use a stem `lane` with stem automation. Gains multiply existing levels. Bass notes and stem bleed can trigger the detectors. The DJ can compare excerpts before deciding whether to use a rule.

Use `if_stems_missing` on a new draft to name a prepared alternative with the same lead order. The check happens during composition. `used_stem_fallback` identifies a substitution. A stem that finishes later does not change a mix already on the decks.

Call `repertoire` with `action:"inspect"` and an item ID to read a saved arrangement. Supply `compose_passage` with that ID as `technique` and a list of `bindings`. Replace a numbered part with a track ID and cue, optionally offset by whole bars on its grid, or replace a sampler part with `sample_key`. For example, `[{"part":1,"id":"a","cue_seconds":60,"bar_offset":-4}]` starts four bars before the beat closest to 60 seconds. The new lead determines tempo. Unchanged parts retain their automation and source references.

### Constraints checked before arming

A passage has 1–24 parts and lasts at most 768 beats or six minutes, whichever comes first. Decks 1–4 play tracks or stems. Their parts cannot overlap on the same deck. Deck 5 accepts up to four simultaneous sampler parts.

The first lead starts at beat zero. Each lead must last through the next lead change. The last lead must cover the end. A lead must be a synced, unlooped full recording. Each lead ID can appear once as lead. Its stems may still be automated.

A synced part must stay within 0.94–1.06 of native speed and within 25 ms of its projected grid. For a free-running layer, `sync:false` uses the requested source cue and native speed. A loop spans 1–64 beats and must fit at least once. The total loop material before repetition cannot exceed 120 seconds.

Use `check_plan` to validate the track order, cues and timing together before changing the queue. Include the outgoing track and use IDs returned in the current turn.

```json
{"order":["a","b","c"],"use_passages":["draft-1"],"use_auditions":["mix-2"],"mix_intents":[{"id":"b","play_through":94}]}
```

The check flags incompatible cues, duplicate exits, missing leads and insufficient time for tempo recovery. Playback continues during the check. Read `deck_status` for the latest position.

Source — [DeckPassage](../Sources/FourFourRadio/Studio/DeckPassage.swift), [PassageTools](../Sources/FourFourRadio/Studio/PassageTools.swift), [PassagePlayer](../Sources/FourFourRadio/Studio/PassagePlayer.swift).

## 8. Worked example with two decks

A test substituted a scripted provider for a live model. The real build 112 dispatcher, catalog, passage resolver and local renderer handled the calls. A and B were 22-second test signals with 120 BPM grids. A was the current track. `search_library` with `{"query":"B","limit":3}` returned one match.

### Arguments to compose_passage

```json
{"parts":[
  {"deck":1,"id":"A","start":0,"end":12,"cue_seconds":2,
   "lead_beat":0,"moves":[{"beat":4,"low":1},{"beat":8,"low":0}]},
  {"deck":2,"id":"B","start":4,"end":20,"cue_seconds":2,
   "lead_beat":8,"moves":[{"beat":4,"gain":0,"low":0},
   {"beat":8,"gain":1,"low":0},{"beat":10,"low":1}]}
]}
```

![Two-deck example with independent gain, bass and lead changes](timing.svg)

### Measure and select

The resolved passage ID was `7E5073-1`. The call to `check_handoff` used `{"passage":"7E5073-1","beat":6,"seconds":2}`. Its rendered attack report counted three checked beats and zero beats with multiple attacks. The test signals verify timing and dispatch. They cannot establish how two drum recordings would sound.

The final call to `choose_tracks` used the following arguments.

```json
{"ids":["B"],"queue_action":"replace","use_passages":["7E5073-1"]}
```

The selection contained B and one prepared passage. The test stopped before device playback. The plan gives B 16 beats at its original rate. Its next cue could start at source second 10, calculated as 2 + 16 × 0.5. Use the ID returned in the current turn when repeating this procedure.

Source — [Example calls and results](example-turn.json), [HandoffCheck](../Sources/FourFourRadio/Audio/HandoffCheck.swift).

## 9. Scheduling and live changes

Read `deck_status` before changing a running arrangement. Output can already contain audio that the listener has yet to hear. An edit must arrive before the producer renders the target beat.

| Status field | Interpretation |
| --- | --- |
| `presented_id` and `presented_seconds` | The lead and source position reported by the output path. |
| `producer_id` and `producer_seconds` | The recording and position the engine is preparing. The producer may already be on a different lead. |
| `rendering` and `render_beat` | The active score and current rendering position. Read `rendering_parts` for part numbers. |
| `scheduled` and `order` | Pending scores and current track order. |
| `next_start` | The final reserved lead and its first usable source times after tempo recovery. Check `earliest_cue_seconds` and `earliest_downbeat_seconds`. |

### Prepare linked sections

Use `arrange_set` for one to four linked sections. Each section accepts the same `parts`, `bus` and `chat_cues` as `compose_passage`, or a single prepared `passage` ID. Each section starts on a different track. End the first section on the track that starts the second. Include any work within that track in the second section.

```json
{
  "sections": [
    {"passage": "DRAFT_A_TO_B"},
    {"join": "bar", "parts": [
      {"deck": 1, "id": "B", "start": 0, "end": 48, "lead_beat": 0, "moves": [{"beat": 32, "gain": 1}, {"beat": 48, "gain": 0}]},
      {"deck": 3, "id": "D", "cue_seconds": 8, "start": 0, "end": 32, "loop_beats": 4, "moves": [{"beat": 0, "low": 0}]},
      {"deck": 2, "id": "C", "cue_seconds": 16, "start": 16, "end": 64, "lead_beat": 40, "moves": [{"beat": 16, "gain": 0, "low": 0}, {"beat": 48, "gain": 1, "low": 1}]}
    ]}
  ]
}
```

Here `join` resolves B’s cue on its first safe downbeat after the preceding section. Use `beat` for the first safe beat, or give an explicit `cue_seconds` and omit `join`. The returned IDs can be rehearsed and revised separately. A failed section leaves earlier drafts available.

For live playback, add `"schedule":true`. The player checks every section against the render clock, existing reservations and track order before committing the batch. If the queue ends at B, add `"append_ids":["C"]` to queue C at the same time. If a check fails, the batch leaves the old reservations and queue intact. Check the receipt. To edit an existing pending section in a later turn, use its scheduled ID as `based_on` in `compose_passage`. Schedule the revised draft to replace the pending one.

### Monitor the time available to plan

The default DJ brief calls for active mixing within tracks and at transitions. During live planning, `recent_layers` summarizes up to three recent leads from completed output buffers. `played_s` gives elapsed playback under each lead. `overlap_s` counts seconds with at least two lead tracks contributing. `layer_s` measures independent parts alongside a lead, and `layer_outside_overlap_s` isolates the time with just one contributing lead. `sampler_s` measures channel 5, counting simultaneous pads once. These times can overlap. They use channel peaks above −40 dBFS per buffer and exclude protected intervals. A seek clears the summary. The DJ decides when to add a part or leave space.

`deck_status.coverage` reports the remaining linked scores in bars and seconds. `continuous_bars` ends at the first stretch of free playback. `first_gap_bars` measures that stretch. `arranged_bars` sums the remaining score lengths, including scored solos. It excludes the gaps and any reserved sections beyond an unplanned handover. The Activity panel shows the arranged bars and queue count separately.

Set `plan_ahead_bars` on `reply` or `choose_tracks` to request more planning when coverage falls below that many bars. The request uses the current research permissions and hourly budget. The player waits for progress or another lead before asking again. A scheduled visit takes priority. Use zero to stop these requests.

### Arm or revise a score

Use `schedule_passage` for leads already in queue order. To remove a pending score, supply its `passage` ID and `cancel:true`. For leads being added now, pass the prepared IDs to `choose_tracks`. Check `recent` for receipts. Scheduling alone does not confirm playback.

The following `revise_passage` example assumes part 2 is playing through beat 32. The current render position must still be before beat 24 when the replacement reaches the producer.

```json
{"passage":"live-id","at_beat":24,
 "edits":[{"part":2,"move":{"beat":32,"low":0}}]}
```

The replacement inherits continuing voices at beat 24. The low band reaches zero at beat 32. Only one edit can wait. A seek, a changed lead, an intervening edit or a missed beat can invalidate the request. Refresh status and plan from the new position.

To end on the current lead, use `exit_beats` of 1–16 with `passage` and `at_beat`. Omit part edits. Finish before the next lead change.

Source — [PassageStart](../Sources/FourFourRadio/Studio/PassageStart.swift), [PassageOutput](../Sources/FourFourRadio/Studio/PassageOutput.swift), [LiveRevision](../Sources/FourFourRadio/Studio/LiveRevision.swift).

## 10. Channel controls, delay and ducking

Passage moves use beats. Pair effects use `at`, a fraction from 0 to 1 across the entire overlap. For a 32-bar transition, `at:0.5` occurs after 16 bars. Setting a target alone can start a ramp well before the intended change. Add a preceding point to hold the original setting.

| Control | Values and behavior |
| --- | --- |
| Gain and three EQ bands | 0–1. Lead gain defaults to 1, layer gain to 0.35. Low, mid and high default to 1. |
| `filter` | −1 to +1. Negative values low-pass, positive values high-pass. Zero is neutral. |
| `echo` and `reverb` | Sends from 0 to 1. Use `shared:true` on participating parts and put common settings on the passage `bus`. |
| Delay and room | `echo_beats` accepts 0.25, 0.5, 0.75, 1, 1.5 or 2. Feedback is 0–0.94. Room decay is 0.4–5 seconds. |

### Change a ringing delay

```json
{"passage":"live-id","part":2,"beats":4,
 "feedback":0.72,"feedback_filter":-0.45}
```

`shape_delay` starts on the next unrendered audio. The example changes the part’s own return over four beats. Provide feedback, a filter setting or both. Allow 1/16 to 64 beats for the change. Omit `part` to address the shared return. To send a particular syllable, automate the echo send in advance. Closing the send leaves the repeats in the delay line.

### Sidechain routing

Set `duck` on the target. The trigger comes from another overlapping channel before its own ducking. In a passage, `source` means physical channel 1–5. In a pair, 1 means outgoing, 2 incoming and 3 the optional loop.

The detector defaults to `kick`, depth 3 dB, threshold −32 dB, attack 4 ms, hold 25 ms and release 180 ms. `full` follows the whole signal. Use `reduction_db` to check that the detector responded.

Source — [ChannelEffects](../Sources/FourFourRadio/Studio/ChannelEffects.swift), [TransitionEffects](../Sources/FourFourRadio/Studio/TransitionEffects.swift), [Sidechain](../Sources/FourFourRadio/Studio/Sidechain.swift).

Both `compose_passage` and `check_plan` include `possible_gaps` when the score leaves at least two beats without an open part. The check scans quarter beats and reports the first six ranges per passage. It considers faders, answer envelopes, sampler hit lengths, gates and retriggers. It does not inspect silence within the source or predict the length of effect tails. A rest is valid. Rehearse the flagged range if the gap was unexpected.

### Open a part during musical gaps

Supply `answer` on a non-lead part. The source must be one part on another deck from 1 to 4 and cover the entire answer. For an isolated source the player reads that stem. For a full recording it needs the vocal stem. The saved score pins the stem version.

```json
{"deck":3,"id":"B","start":4,"end":16,"cue_seconds":32,
 "answer":{"source":1,"min_beats":1,"fade_beats":0.125,"threshold_db":-38,"floor":0.1}}
```

[PhraseAnswer](../Sources/FourFourRadio/Studio/PhraseAnswer.swift) measures stereo level in 1/64-beat bins at the resolved cue and playback rate. The source can loop. The measurement precedes EQ, sends and fader changes. The level must stay below threshold for at least the requested duration and both fades. The answer multiplies the fader by a smooth envelope. A floor of 0.1 keeps 10% of the fader gain outside each opening. FX tails can continue. Review `first_gaps_beats` and listen to the result. The detector follows signal level and cannot identify words.

## 11. Stems, loops and the sampler

### Separate or reuse a source

Use `layer_sources` to find material or check known IDs. `request_stems` accepts one `id` or up to 12 distinct `ids`. Set `check_only:true` to inspect readiness without starting a job. The station runs one local separation job at a time. A passage can use any available audio while other stems are in the queue.

`compose_passage`, `arrange_set` and `deck_status` report available four-part sets and queued jobs in `lead_stems` for each main deck. A null `eta_s` means the completion time is unknown. Pending arrangements automatically watch their tracks for new stems. Use `revisit_stems` to watch additional track IDs.

When `stem_updates` reports new files, check `seconds_to_render` before revising a passage. To use the new stems, edit with `compose_passage` and `based_on`, rehearse the change and schedule the replacement. Completing a separation leaves the scheduled audio unchanged.

The initial DJ context and `deck_status` with `compact:true` or a nonempty list of up to 12 `stem_ids` include `stem_worker` with `outstanding`, `capacity` and `remaining_seconds`. At most 12 station jobs can be outstanding. Duplicate requests reuse the same job. Cached results remain available when the queue is full or the hourly allowance runs out. The default allowance is 15 minutes. Settings also offers Off, 5, 30 and 60 minutes. The station charges time from job start through completion, including cache lock waits, failures and cancellation. Completed jobs count for an hour after they finish. The balance survives a chat reset and app restart. On exhaustion the station cancels active work and drops pending jobs. The batch upgrade utility runs separately.

The optional MLX worker starts with an isolated Python environment and a macOS sandbox. It receives staged audio, no credentials and no network access. The job folder is its only writable data directory. If the sandbox cannot start, the job fails. Cancellation, exhaustion or a 15-minute timeout requests termination. An unresponsive worker gets two seconds to exit before forced termination. The installer uses separate hash lists for runtime and build dependencies.

Use `layer_sources` with a stem to search prepared windows. Keep the returned track ID, `stem_set` and cue together. `compare_stems` accepts two to six choices and a duration of 0.1–8 seconds. Listening is optional. The [setup guide](#optional-stem-separation) covers separately installed models, versioned storage and the upgrade utility.

A part with `stem:"vocals"` plays an isolated source. A full track with `stem_moves` can control drums, bass, vocals and instruments independently on the same deck. It needs all four aligned files. Separate lanes follow the original pitch-lock splice and loop seam. With all stem levels at 1 the deck uses the original recording. Only the changes require separated audio.

In a pair audition, a third-deck loop uses a distinct recording, four or eight beats and a verified automatic overlap of at least eight bars. The loop needs a suitable grid, a usable attack estimate and enough source material outside protected sections. Use a passage for independent deck parts.

### Find and compare prepared stems

To look for two bars of piano, call `layer_sources`. Each page checks six tracks by default. Follow `next_offset` even if a page has no matches. With a known track ID, pass `ids` to find up to three windows in that track. Search uses existing stems and runs locally.

```json
{"stem":"piano","bars":2,"bpm":125,"genre":"house","limit":6}
```

Use `cue_seconds` for the bar boundary or `first_active_s` to locate an attack. To compare two performances with `compare_stems`, substitute the returned IDs, stem versions and source times below. Add `"listen":true` to receive one six-second comparison clip.

```json
{"seconds":3,"choices":[{"id":"A","stem":"piano","stem_set":"version-A","start_seconds":32},{"id":"B","stem":"piano","stem_set":"version-B","start_seconds":96}]}
```

### Capture and trigger a sample

`sample_bank` with no arguments lists available cuts, phrases and recent master bounds. A source cut needs `id`, `name`, `start_seconds` and either `seconds` or `beats`. Add `slice_beats` to produce a numbered set of up to 16 slices. A master cut needs `name`, `master_beat` and `beats`. Both accept 0.02–8 seconds of sound. The master position belongs to the rolling output clock.

Put this `sampler` object in a deck 5 part with `start` and `end`. Omit `id`, `cue_seconds` and `stem`. The key identifies the source.

```json
{"key":"pad-key","repeat_beats":4,"root":"C4",
 "hits":[{"beat":0,"note":"C4"},
         {"beat":2,"note":"G4","keep_duration":true}]}
```

Use a `groovebox` lane with `groove` to transfer timing and accents directly. `sample_bank` with `groove_key` can report the measurements. Only cuts made in seconds need a source BPM. `repertoire` with `groove_only:true` saves a reusable rhythm without audio. See [the sampler reference](Groovebox.md) for pattern changes, slice order, morphs and recall.

One part retriggers its voice. Use overlapping parts for polyphony. Each pattern accepts 1–64 hits within one octave of the root. Pitch normally changes duration. Use `keep_duration` or `duration_beats` to separate them. Fitted lengths must be 0.5–2 times the source. Use `gate` to cut a sound shorter.

Source — [DeckStems](../Sources/FourFourRadio/Studio/DeckStems.swift), [RadioStems](../Sources/FourFourRadio/Studio/RadioStems.swift), [LoopLayer](../Sources/FourFourRadio/Studio/LoopLayer.swift), [SampleSequence](../Sources/FourFourRadio/Studio/SampleSequence.swift).

## 12. Audio rendering and device output

`Output` has a serial producer queue, a preparation queue and a separate queue for route checks. The producer owns the mix bus and passage rack. Audio continues from the prepared queue while the director waits for the provider.

![Source decoding, playback, recording and presentation](audio.svg)

### Rendering

`PCMReader` opens the file with Core Audio. `StereoPages` retains two pages of 32,768 source frames to read across splice boundaries. `TimeStretch` selects overlapping grains, advances their nominal positions at the requested rate and plays the samples within each grain at native pitch. Both stereo channels use the same splice.

The engine mixes stereo at 48,000 frames per second. An ordinary block contains up to 4,096 frames, about 85.3 ms. The producer can shorten a block to stop exactly at a cue, a part boundary or a revision. A model call never runs on the device callback.

### Output routes

| Route in build 133 | Backend and scheduled lead |
| --- | --- |
| Built-in or Bluetooth | `RadioQueueOutput` uses Audio Queue with a 0.5 second target. |
| AirPlay | Select AirPlay as the Mac output first. Audio Queue targets three seconds of queued audio. |
| Other wired devices | `RadioMediaOutput` uses an AV sample buffer renderer. Its normal target is 0.35 seconds. |

These values describe buffering targets. They do not measure acoustic latency. On a route change, the producer retains unpresented blocks and submits them in order to the new output.

Source — [Mix](../Sources/FourFourRadio/Audio/Mix.swift), [TimeStretch](../Sources/FourFourRadio/Audio/TimeStretch.swift), [RadioQueueOutput](../Sources/FourFourRadio/Audio/RadioQueueOutput.swift), [RadioMediaOutput](../Sources/FourFourRadio/Audio/RadioMediaOutput.swift).

## 13. Recording and performance review

The producer can render ahead, discard audio after a seek and resubmit blocks after an output change. The station updates played-set cues and the rolling master when the output reports presentation. The recorder logs a block after its writer accepts it. Speaker volume is downstream of both captures.

The WAV writer resamples in floating point. Above 0.97 it progressively reduces both channels together toward a peak of 0.995 before conversion to 16-bit stereo. Tests exercise input buffers as short as one frame and verify the final frame count.

For arranged passages the producer also captures up to 256 completed blocks of individual deck signals and the shared return. The largest history occupies 48 MiB of sample data. `recent_master.channel_ranges` reports the actual available intervals. An interval ends at a seek or an unavailable block. Specify `channels` with `master_beat`, `beats` and `name` on `sample_bank`. Decks 1–5 include their local processing. Channel 6 is the shared return alone. The fade to the lead affects every tap, including the effects return. These signals precede the master limiter. Each new cut reports `capture_stage` as `channels_pre_limiter` or `master_post_limiter`. Cuts and recent performance reviews must stay on one side of a seek. A selected sum exceeding full scale is attenuated uniformly. Omitting `channels` reads the ordinary master, available for up to 128 beats.

### Studio

**Settings → Playback → Save separate channels for Studio** is off by default. Turn it on before starting a recording to capture separate channels. The normal WAV remains independent. A companion `.djset` folder stores the 48 kHz channel contributions, arrangement drafts, sample recipes, edits and rendered replacements. Keep it with the WAV. Allow about 1.4 GB per active stereo channel per hour. A protected interval, low space or a stalled writer disables multitrack capture for that recording. The normal WAV can continue.

Use **Activity → Recordings → Studio** to export the original or a saved version. The export contains a stereo float master and optionally six aligned WAVs for decks 1–4, sampler and shared effects. Each contribution includes the common limiter trim. The master matches the presented mix before output volume and before conversion to the regular recording format. Export runs locally without a model request.

Ask the DJ to change a section, append a passage or save an alternate ending. `set_studio` uses a recording ID from `review_performance`. Use `inspect` for section numbers, times and versions. Use `open` with a section or replacement recipe to recover a draft for `compose_passage` and `rehearse_passage`. Free play and ordinary transitions expose cues and settings. Editing from a draft needs its original tracks, stems and samples. Channel edits and exports use the captured audio.

Use `save` with a name, `start_seconds` and either a prepared passage or a deck and gain. Omit `end_seconds` to replace the ending or use the original duration as the starting point to append. Set `version` to continue a previous edit. Regions use original recording times. An edit to the same interval replaces it in the new version. Other edits must be disjoint. A replacement may change duration. The original and previous versions remain available.

### Listener feedback

During playback, short reactions such as “that was brilliant” can save a local note with the track IDs, current plan, arrangement, control settings and up to eight seconds ending at the time of the message. Prefix a comment with `/feedback ` to make the intent explicit. Capture respects seeks and protected sections. The library keeps the latest 32 clips. Notes persist across model changes. Use `recall_notes` with `listener-feedback` and pass the `evidence_id` to `review_performance`.

The Mac keeps up to three four-second clips of recent lead changes in memory, including transitions that raised no warning. These come from completed output buffers before speaker volume. A busy Mac may skip a window. Seeking or clearing the mix drops these clips. The app excludes protected intervals.

During playback, a planning request can tell the DJ about the latest handoff once. The DJ decides whether to listen. This uses the existing clip allowance and requires no recording or Studio session. Call `review_performance` without arguments for `recent_handoffs`, then pass only `evidence_id` and `listen:true` to hear one. When the DJ reports what it heard in `clip_reports`, later planning turns can see up to two short observations from those handoffs in `recent_mix_observations`. The library notebook tags listening reports from actual mixes with `presented`. These reports do not change listener preferences.

Master warnings retain separate time windows. The last eight flagged windows are cached in memory until reset. `review_performance` returns measurements by default. Audio requires `listen:true` and clip allowance. Attack timing, drift, overlapping isolated vocal energy and sustained energy in the same band are estimates. They do not establish whether a transition worked musically.

### Three ways to inspect a performance

| Call | Evidence |
| --- | --- |
| `deck_status` | Current engine state and recent scheduling receipts. The producer can be ahead of the listener. |
| `read_set` | The latest available Mac set, in pages of 48 cues. Start at cue 1 and follow `next_cue`. Cue time identifies a lead change or a layer’s first signal. |
| `review_performance` | Recent master measurements, a completed recording timeline or a short audio comparison. |

`RecentMix` retains up to 128 beats of stereo master audio. Call `review_performance` with `{}` for current bounds and finished recording IDs. A recording ID alone returns timeline changes. A request with `seconds` selects 1–12 seconds.

```json
{"recording":"recording-uuid","start_seconds":42,"seconds":6}
```

Use an ID returned by the listing. The example measures seconds 42–48 of the recording. For recent audio, omit `recording`. Without a start time the default is the latest interval. To align to the last played passage, supply its ID and beat. Another passage requires an explicit start for beat comparison.

A review reports levels and up to 12 control snapshots across the interval. `difference_rms_dbfs` measures the sample difference from a reference. A small timing offset alone can increase that difference. A missing recording, changed file or protected interval can prevent review.

### Check a rehearsal against playback

After `rehearse_passage`, the Mac keeps up to four full-mix excerpts for this planning turn. Revising a passage with `based_on` checks the latest rehearsed window at the same beat and duration. The `window_check` result reports what changed in that excerpt. Solo and muted checks stay separate. A new tempo or a shorter arrangement may require a new window.

For scheduled passages and pair transitions selected with `use_auditions`, the Mac compares completed stereo output with the matching rehearsal before speaker volume. **Activity → Master signal** and `review_performance` show the results. A common timing offset measures movement of the entire mix, up to 10 ms in either direction. It cannot identify a late kick on one deck. A match means the rendered mix followed the rehearsal. It cannot establish musical quality or verify the speaker output.

### Review a recording

Pause playback and open **Window → Recordings** (Shift-Command-R). Choose **Lead changes** or drag the slider. **Scan levels** checks the recording locally for level changes and quiet gaps. It compares two seconds either side of each point, looking for changes of 5 dB overall or 8 dB below 130 Hz. Choose **Levels** to preview a change.

**Review with DJ** sends the chosen point to the model for investigation. It can request permitted audio excerpts and save observations. This uses the DJ budget. Resuming playback stops the review.

For text-only review across sets, open **Activity → Set reviews → Review past sets**. Work starts with the newest set. Pause and resume from the last saved batch. **Review new mixes automatically** is on by default. It yields to listener requests and queue refills.

### Set notes

`handwritten_set_notes` finishes a listener turn by creating a PDF from the recorded cues. Add optional text of up to 48 characters per cue. The output folder is `~/Music/DJ Harness Set Notes`.

Source — [PresentedAudio](../Sources/RadioBackend/PresentedAudio.swift), [PerformanceReview](../Sources/FourFourRadio/Studio/PerformanceReview.swift), [PlayedSet](../Sources/FourFourRadio/Notes/PlayedSet.swift), [SetNotes](../Sources/FourFourRadio/Notes/SetNotes.swift).

## 14. Memory and saved arrangements

The standalone app stores music memory in SQLite under `~/Library/Application Support/DJ Harness/Music Memory`. It derives the file name from the resolved library path. Moving the library or choosing another XML export path can select a different store.

| Lifetime | Stored material |
| --- | --- |
| Current request | Clip IDs such as `c2_1`. Attach observations to the clips in the current request. |
| Director turn | Draft passage IDs and audition IDs. Select or save a version before the turn ends. |
| Current chat | Up to 64 library cuts and 16 named phrases can survive relaunch. Named search sets and the last eight temporary master cuts stay in memory only. |
| Library | Notes, directed pairings, analysis guidance, repertoire items and completed recording timelines. These can survive a provider change. |

### Write a relationship

Use `connect_tracks` with two known IDs. Repeating the same direction updates its reason. Use `explore_connections` with route `notebook` to find the saved direction.

```json
{"pairs":[{"from":"A","to":"B",
 "reason":"Bring in B after the vocal ends on A."}]}
```

Use `save_note` for more general knowledge. A key replaces the entire previous note. Supply a key of 1–160 characters, text of 1–3,000 and a source of 1–1,000. Attach up to 12 known track IDs and 24 tags. `recall_notes` can retrieve by text or IDs.

### Save a performance for another set

Use `repertoire` with `action:"save"`, a name and one of `passage`, `audition_id` or `key`. Search by credits or notes. `annotate` replaces supplied fields. `recall` checks the original recordings and prepares a fresh item. Scheduling remains a separate decision.

Saving a master cut stores a local copy of up to eight seconds. Ordinary cuts keep source references. A phrase that needs an evicted temporary master cut can expire unless saved to the repertoire.

Source — [MusicMemory](../Sources/FourFourRadio/Library/MusicMemory.swift), [Repertoire](../Sources/FourFourRadio/Studio/Repertoire.swift), [RadioSampler](../Sources/FourFourRadio/Studio/RadioSampler.swift).

## 15. Research, clips and cost controls

### Research between selections

A turn can return `check_back` with a positive delay in seconds and a purpose. The station can schedule another visit on the same track. `caught_up:true` signals that research can wait. Queue refills and listener instructions take priority.

`library_coverage` reports gaps and saved guidance. `review_saved_work` lists work committed since the handover. `save_handoff` stores an `analysis_handoff` for the next run and can add a `playback_guide` and `next_analysis`. `fresh_context` continues with a temporary handoff. Save durable work before dropping the old context.

Automatic set review uses text, track credits and available cue evidence. It runs in batches of up to eight transitions and can review a shorter batch when playback pauses or stops. It sends no audio. A logged transition proves that the player ran it. Listening evidence and listener feedback are separate.

### Audio access

The app enables audio only for OpenAI API-key access with `gpt-6.3-astra` or a matching date-suffixed ID. This is an application check. The provider can still reject a request. Account access and the Anthropic adapter use text results.

The playback allowance is off, 12 seconds or 30 seconds per turn. Each requested listening excerpt lasts 1–12 seconds. The app sends verified 24 kHz, 16-bit mono PCM. A later request retains the reference and listening report without resending the waveform. `clip_reports` maps current clip IDs to observations of up to 240 characters.

### Reproduce the checks

Run `DJ_REFERENCE_DIR="$PWD/Documentation" swift test --filter ReferenceTests` from the standalone project using the test environment below. This uses fixture tracks and a local provider response. Run `DJ_LONG_RENDER=1 swift test -c release --filter LongRenderTests` to exercise 7,200 seconds of generated signal in an accelerated renderer. This checks continuous capture and memory growth. Wireless routing, device timing and provider latency need a separate live test.

### Spending

For supported priced connections the default policy estimates US$2 per rolling hour. The ledger reserves a cost before the request and settles it with reported usage. Network failures can leave a reservation in place. The estimate cannot guarantee the provider’s invoice.

Request-based research uses a separate listener grant. `suggested_requests` proposes an amount. The user grants it. The balance is held in memory. Local-only mode prevents paid DJ work.

**Activity → Chat usage** shows estimated input, output and cache costs. Cost per hour of music uses completed playback time, excluding pauses and auditions. The budget uses elapsed clock time. New Chat clears the display and keeps the rolling budget.

If a metered call returns `identical_to_local_result`, pass its `local_result` number to `read_result` to recover the full JSON during that turn. The local buffer holds up to 48 reports or 2 MB.

Source — [DJSpending](../Sources/FourFourRadio/Director/DJSpending.swift), [DJResearchBudget](../Sources/FourFourRadio/Director/DJResearchBudget.swift), [AudioComparison](../Sources/FourFourRadio/Director/AudioComparison.swift), [SetReview](../Sources/FourFourRadio/Library/SetReview.swift).

## 16. Build, test and extend

Use macOS 14 or later and a Swift toolchain that includes Swift Testing. Run the following commands from the standalone repository root.

```sh
sh Scripts/build-app.sh
frameworks=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
export DYLD_FRAMEWORK_PATH="$frameworks"
swift test --disable-xctest --no-parallel
```

The build script creates a locally signed app under `dist`, verifies its signature and runs the self-test. It prints the final path. The tests use generated audio and simulated provider responses. For the optional local four-deck render, set `RADIO_LIBRARY_XML` to a library export and `RADIO_PASSAGE_CHECK` to four comma-separated IDs of long, gridded tracks.

### Input dependencies

An audio folder or rekordbox XML works without a database key. Direct `master.db` access uses a locally supplied key in Keychain and a read-only transaction. Re-export XML to the same path before re-syncing it.

### Optional stem separation

Expand **Settings → Music source → Stem processing and storage** for space used in the optional separator cache. The counts include complete sets at the current model revisions. The space total also includes older versions and incomplete files. Select **Refresh** during a batch upgrade.

The Mac can create four aligned stems with a local installation of Demucs-MLX. The app works without it. For a song such as `Orbit.wav`, you can also provide `Orbit.stems/` alongside the track with vocals.wav, instruments.wav, drums.wav and bass.wav. The folder scanner skips those directories.

The tested worker uses Apple Silicon, macOS 15 or later, Python 3.12 and Demucs-MLX 1.4.6. Use **Settings → Music source → Demucs → Choose installation** to select the prepared runtime folder. Alternatively put it in `~/Library/Application Support/DJ Harness/Demucs` or set the `DJ_HARNESS_DEMUCS` environment variable to its absolute path when launching the executable. Select a trusted installation. The worker runs its Python interpreter.

    Demucs/
      python/bin/python3
      model/htdemucs.safetensors
      model/htdemucs_config.json

The tested Python environment also contained mlx 0.31.2, mlx-metal 0.31.2, mlx-audio-io 1.3.11, mlx-spectro 0.2.4, numpy 2.5.3, scipy 1.17.1, packaging 26.3 and tqdm 4.70.0. Supply the HTDemucs model in the MLX format. Check the two expected file digests in [DemucsWorker.py](../Sources/RadioBackend/DemucsWorker.py). A plain PyTorch checkpoint or a command on the shell search path is insufficient. The app does not download an interpreter or weights during playback.

To test an installation, run the build with the environment variable set. The self-test creates four stems from generated audio and checks their frame counts. The worker also checks that the sum of all four stems reproduces the input. If the installation is absent, the DJ can still play complete tracks and precomputed stems.

When the DJ requests stems, [RadioStems](../Sources/FourFourRadio/Studio/RadioStems.swift) runs one job at a time. Playback continues while the worker prepares the files. The app publishes the result only after validation and reuses it for an unchanged track. Quit the app before clearing `~/Library/Caches/DJ Harness/Stems` to reclaim space.

#### Alternative separators on Apple Silicon

Under **Stem processing and storage**, choose **Local separation per hour**. The default is 15 minutes. Choose Off to use cached stems only. The allowance covers station jobs, including failed attempts and time waiting for the cache lock. The separate Stem Upgrade app and model spending have their own controls.

The optional worker runs under a macOS sandbox with no network access. It reads the staged audio, its code, the runtime and model files. It writes to a temporary job directory. If macOS cannot start the sandbox, separation stops. The installer uses a network connection to download the pinned packages and models. Python runtime and build dependencies have separate version and hash lists in `Scripts/separation-requirements.txt` and `Scripts/separation-build.txt`. Install `uv` and CMake before setting up a new environment.

Install the optional workers with `sh Scripts/install-separation.sh` from the project root. The script uses `uv` to create a separate Python 3.12 environment under `~/Library/Application Support/DJ Harness/Separation/v1`. Allow about 12 GB for the environment and model files. To install a subset, append the model names separated by spaces. Relaunch the app after installation. The [installer](../Scripts/install-separation.sh) pins each model revision and verifies the BS-RoFormer checkpoint before conversion. The source licence does not grant rights to the third-party model files. The [BS-RoFormer SW model card](https://huggingface.co/enerjazzer/BS-ROFO-SW-Fixed) lists the weight licence as unknown. The [MLX package notices](https://huggingface.co/ssmall256/mlx-audio-separator/blob/main/THIRD_PARTY_NOTICES.md) confirm that the installer’s checkpoint matches those weights. Check the rights separately before redistribution or commercial use.

| `model` in `request_stems` | Available `stem` values | Source |
| --- | --- | --- |
| `htdemucs_ft` | vocals, drums, bass, instruments | [HTDemucs FT](https://huggingface.co/iky1e/demucs-mlx) |
| `mel_roformer` | vocals, instrumental (original minus vocals) | [Mel-Band RoFormer](https://huggingface.co/mlx-community/mel-roformer-zfturbo-vocals-v1-mlx) |
| `bs_roformer` | vocals, drums, bass, guitar, piano, other, instruments (guitar + piano + other) | [BS-Roformer-SW](https://github.com/nomadkaraoke/python-audio-separator/releases/tag/model-configs) |
| `sam_audio` | target (mono, duplicated to stereo) | [SAM Audio Large FP16](https://huggingface.co/mlx-community/sam-audio-large-fp16) with [T5](https://huggingface.co/t5-base) |

Omit `model` to prepare the preferred full separation, BS-RoFormer when installed. DJ Harness uses a complete BS-RoFormer set first, then a full HTDemucs FT set, then the original stems. An explicit choice overrides that order. Request `model` = `original` to prepare the original Demucs version, or set `stem_set` to `original` to play or compare it. A saved pad or rehearsed score retains its selected files. The DJ receives `preferred_separator` and `separation_models`. For example, to compare two vocal extractions, request the same window twice.

```json
{"id":"track-id","model":"htdemucs_ft","start_seconds":40,"seconds":8}
```

```json
{"id":"track-id","model":"mel_roformer","start_seconds":40,"seconds":8}
```

The first three models can process a full recording if both times are omitted. SAM Audio needs a 0.1–24 second window and a short `target` description such as “the muted trumpet behind the voice”. Repeat a request with `check_only:true` to check progress. Use `layer_sources` with `ids` to see completed versions. In `compare_stems`, substitute the returned keys for A and B.

```json
{"id":"track-id","start_seconds":42,"seconds":3,"choices":[{"stem":"full"},{"stem":"vocals","stem_set":"A"},{"stem":"vocals","stem_set":"B"}],"listen":true}
```

The response gives the levels and order of each choice. Only `listen:true` sends the comparison audio to an audio-capable model. These three choices use nine seconds of the existing clip allowance. A comparison accepts 2–6 choices of 0.1–8 seconds each. The player adjusts the level of the preview and limits the boost to 4×. The stored stems keep their original levels.

Use the chosen `stem_set` and `stem` together in `sample_bank` or a `compose_passage` part. On HTDemucs FT and BS-RoFormer, use `stem_set` with `stem_moves` for independent automation of the four main parts. Rehearse the arrangement to check the result in the mix. Times refer to the original recording, including for short windows.

The [worker](../Scripts/SeparateAudio.py) runs locally with the model hub offline. Separate caches under `~/Library/Caches/DJ Harness/Separations/v1` distinguish the source file, model revision, time range and description. An unavailable version never falls back to a different stem. Removing a cached version also removes the source for saved pads that use it. Recreate it by repeating the original request.

#### Upgrade older stems

Build `Stem Upgrade.app` with `sh Scripts/build-stem-upgrade.sh`. It matches the original 4/4, 4/4 radio and DJ Harness caches against the local library index. Choose FT or BS-RoFormer and click Start. The utility reads the source recordings again. It leaves older versions and the library intact. Pause after a track, or quit and resume later. Each scan skips existing results. A source that is offline or no longer matches its fingerprint is skipped.

DJ Harness automatically prepares an upgrade when the current or next track already has an older Demucs or HPSS cache. This also applies when making a new sample from the default stems. Without a ready upgrade the legacy files remain playable. The apps share a writer lock and a stem cache limit. It defaults to 256 GB and can be changed in **Settings → Music source → Stem processing and storage**. Changing the limit has no immediate effect on files. On the next separation the player estimates space for the missing versions in the batch. It reserves the largest temporary input, allows 2 GB of free disk space and aims for another 1 GB of cache headroom. It removes complete separations in order of last use until the batch fits. Playback, queued tracks, scores in use and saved repertoire references are protected. Library scans and status checks do not change the order. Older sets initially use their creation timestamp. If only part of the batch fits, the player prioritises the current job. The separate bulk upgrader stops at the limit to avoid replacing recently prepared work. The original Demucs cache is separate. See `~/Library/Application Support/DJ Harness/Separation/v1/upgrade.log` for progress and failures.

### Add a model tool

1. Define its arguments with `Director.tool`. Add it to the appropriate feature gate in `Director.tools`. Give the model units and failure conditions.
2. Add runtime checks in the appropriate selection handler. Use `SelectionStudio`, `SelectionAuditions` or `SelectionLibrary` for those tool groups. Recheck permission, source IDs and limits. Use a separate preparation job for work that can block playback.
3. For a live operation, add a `PassageCommand` and handle it on the output worker. Reject stale state before changing playback. Return a receipt and add the activity label.
4. Test both provider formats, disabled capabilities and malformed input. For playback changes, compare rehearsal with rendered audio and test a seek between planning and commit.

Source — [Build script](../Scripts/build-app.sh), [Database reader](../Sources/RadioDatabase/SQLCipherConnection.swift), [Demucs worker](../Sources/RadioBackend/DemucsWorker.py), [Tests](../Tests/FourFourRadioTests).

## 17. Fault isolation

### A proposed change did not play

Start with `deck_status`. Compare `presented_id`, `producer_id` and `order` with the proposed lead order. Check the passage ID in `scheduled`, `rendering` and `recent`. An ID returned by `compose_passage` proves that the draft resolved. It says nothing about whether the player accepted it.

| Observation | Next check |
| --- | --- |
| A track appears in a search but cannot lead. | Check eligibility, the exact recording ID and the IDs seen in this turn. A loop source may be suitable only as a layer. |
| The first cue is too early. | Read `next_start` again. Use the returned downbeat and leave time for the player to prepare the score. |
| A revision missed its beat. | Compare `at_beat` with `render_beat`. Select a later beat on the same score only if it is still active. |
| Audio tools disappeared. | Check the connection, model ID, clip allowance and mix settings. Check which functions the latest request offers. |
| The meter moves but the device is silent. | Check output selection, device volume and the presentation clock. A producer peak proves that the app made samples. It cannot confirm sound at the speaker. |
| A blend has two kick attacks. | Compare the same beats before and after reducing one drum part. Inspect the attack report and listen to the rendered handover if clips are available. |

### Reproduce a timing error

Record the build, output route, play ID, seek token, passage ID, source cues, control moves and both clock positions. Compare the prepared mix with the presented recording at the same passage beat. A different clock position can make two identical renders appear to disagree.

Source — [PassageStartTests](../Tests/FourFourRadioTests/PassageStartTests.swift), [HandoffCheckTests](../Tests/FourFourRadioTests/HandoffCheckTests.swift), [RadioOutputTests](../Tests/FourFourRadioTests/RadioOutputTests.swift), [ReviewRegressionTests](../Tests/FourFourRadioTests/ReviewRegressionTests.swift).

## 18. Tool index for library and turn control

These 20 functions appear in a live text request with library memory, a set log and transport controls available. The mixing tools appear in section 19. The required fields come from the exported function definitions. A dash means the schema has no required top-level field. The selected operation can require additional arguments.

| Function | Required fields | Result or effect |
| --- | --- | --- |
| `tool_help` | `tools` | Look up details for one to four available tools on the Mac. |
| `browse_library` | `field` | Count values in one metadata field. |
| `list_tracks` | — | Page through compact catalog rows. |
| `search_library` | — | Rank and page eligible recordings. |
| `inspect_tracks` | `ids` | Read metadata and analysis by ID. |
| `inspect_region` | `id` | Map a range of bars in one recording. |
| `explore_connections` | `seed_id` | Find links from a known track. |
| `preview_transition` | `from`, `to` | Estimate entry and exit for a pair. |
| `choose_tracks` | `ids` | Return tracks and queue instructions. |
| `post_chat` | `message` | Post a short message and continue planning. |
| `reply` | — | Finish the turn with the existing queue. |
| `recall_notes` | — | Search the library notebook. |
| `save_note` | `key`, `text`, `source` | Write or replace a sourced note. |
| `connect_tracks` | `pairs` | Store directed links and reasons. |
| `library_coverage` | — | Count observations and gaps. |
| `review_saved_work` | — | Check progress since the handover. |
| `save_handoff` | `analysis_handoff` | Replace durable analysis guidance. |
| `fresh_context` | `handoff` | Continue with a shorter conversation. |
| `read_set` | — | Page through the latest set cues. |
| `handwritten_set_notes` | — | End the turn and create a set PDF. |

### End a turn

A direct listener request can set `transport` to `pause`, `resume` or `skip` on `reply`. The model can also supply `message`, `activity`, `set_plan`, `notebook` and `mix_question`. The station accepts a mix question only on a background turn when feedback is due. A proposed `suggested_mix_preferences` change requires listener acceptance before it becomes a saved preference.

Source — [Function definitions](tool-schemas.json), [ToolCatalog](../Sources/FourFourRadio/Director/ToolCatalog.swift), [Selection](../Sources/FourFourRadio/Director/Selection.swift).

## 19. Tool index for mixing and listening

### Analyzed mix points

The following functions are available with live deck control and stem preparation. These operations can use local analysis without a listening clip.

| Function | Required fields | Result or effect |
| --- | --- | --- |
| `find_passages` | `kind` | Search local windows by sound. |
| `layer_sources` | — | Inspect suitable layers and stems. |
| `request_stems` | — | Check files or queue separation. |
| `sample_bank` | — | List, cut, slice, measure or resample. |
| `groovebox` | — | Build a patch, sequence, transferred groove or rhythm morph. |
| `check_plan` | `order` | Check cues, availability and timing before scheduling. |
| `compare_stems` | `choices`, `seconds` | Measure or listen to separated parts. |
| `compare_transitions` | `seconds`, `variants` | Measure alternative local renders. |
| `arrange_set` | `sections` | Prepare linked arrangements and optionally schedule them together. |
| `compose_passage` | — | Resolve, read or change a draft. |
| `check_handoff` | `passage`, `beat`, `seconds` | Measure attacks at a lead change. |
| `deck_status` | — | Read clocks, reservations and receipts. |
| `schedule_passage` | `passage` | Arm or cancel a queued score. |
| `revise_passage` | `passage`, `at_beat` | Edit or exit a live score on a beat. |
| `shape_delay` | `passage` | Change live feedback or its filter. |
| `review_performance` | — | Inspect a master or recording interval. |
| `repertoire` | — | Save, inspect, annotate or recall an item. |
| `set_studio` | `action`, `recording` | Inspect or edit a completed multitrack recording in a listener turn. |
| `start_opening` | `id` | Start a track, reserve an opening pair or play a prepared chain while stopped. |
| `reserve_opening` | `id` | Reserve a first track while stopped. A reason can request more preparation time. |

### Listening clips

The full listener request offered four more functions. `find_loop_sources` returns candidates. The other three request audio. Provider web search has a separate definition.

| Function | Required fields | Result or effect |
| --- | --- | --- |
| `listen` | `id`, `start_seconds`, `seconds` | Request a clip from one source. |
| `audition_transition` | `from`, `to`, `seconds` | Hear a pair with optional layers. |
| `find_loop_sources` | `target_bpm` | Find loop candidates for an audition. |
| `rehearse_passage` | `passage`, `beat`, `seconds` | Hear the combined arrangement. |

The opening tools only appear for eligible listener requests while stopped. With hourly metering, `read_result` retrieves the original JSON for a compacted result using its `result` number.

A separate library exploration request has its own list. It can inspect music and write notes without queue or transport control. Check the current request before reusing any call from a listener turn.

Source — [Function definitions](tool-schemas.json), [ToolCatalog](../Sources/FourFourRadio/Director/ToolCatalog.swift), [StudioToolsTests](../Tests/FourFourRadioTests/StudioToolsTests.swift).

## 20. Provider messages and results

These examples show the individual blocks that `Director.select` reads and writes. The surrounding messages and authentication belong to the provider adapter. The example IDs `c1` and `t1` identify calls. Neither is a library ID.

### OpenAI API key

```json
{"type":"function_call","name":"search_library","call_id":"c1",
 "arguments":"{\"query\":\"B\",\"limit\":3}"}
```

The director decodes the string in `arguments`, runs the search and encodes its answer as a string. A search with no matches can return this block.

```json
{"type":"function_call_output","call_id":"c1",
 "output":"{\"total_matches\":0,\"tracks\":[]}"}
```

### Anthropic

```json
{"type":"tool_use","name":"search_library","id":"t1",
 "input":{"query":"B","limit":3}}
```

```json
{"type":"tool_result","tool_use_id":"t1",
 "content":"{\"total_matches\":0,\"tracks\":[]}"}
```

### Dispatch and completion

The dispatcher skips a function block without a call ID. If it cannot decode the argument string as an object, the implementation substitutes an empty object. For a listing tool that can still be a valid request. Adapters should reject malformed JSON before sending a call.

The result field can also contain a plain message such as `Unknown tool.`. Keep the call ID with the result even when the function fails. During a restricted selection round the director can ask for a search or a corrected selection.

The [test trace](example-turn.json) records decoded objects for a successful search, draft and measurement. Its final `choose_tracks` has no result block because the director returns a Swift `Selection` to the station.

Source — [Director](../Sources/FourFourRadio/Director/Director.swift), [DirectorConversationTests](../Tests/FourFourRadioTests/DirectorConversationTests.swift), [AnthropicSelectionTests](../Tests/FourFourRadioTests/AnthropicSelectionTests.swift).

## 21. Swift interfaces and state ownership

The interfaces below are internal to the executable target. A Swift test can use `@testable import FourFourRadio`. An external process cannot call these types directly.

### Request a selection

The following call assumes an initialized director, catalog, playback snapshot and `DJTurn`. It enables the mix planner and sets the audio allowance to zero for this call.

```swift
let decision = try await director.select(
    catalog: catalog, instructions: [request], notes: notes,
    history: history, current: current, excluded: excluded,
    playback: head, queued: queue, listenerTurn: true,
    clipSeconds: 0, mixPoints: true, dj: turn
)
let songs = decision.songs(in: catalog)
```

`Selection.songs(in:)` looks up the IDs and attaches per-track instructions. It skips missing IDs. The caller still has to apply `replyOnly`, `transport`, timing, queue action and prepared passages. Passing only `songs` to a player loses those decisions.

### Commands on the output worker

`DJTurn.deckControl` is an optional asynchronous callback on the main actor. It takes one `PassageCommand` and returns a string. `Output.performance` forwards it to the producer. Only the producer changes `PassageRack.playing` and its waiting scores.

| Command | Producer operation |
| --- | --- |
| `status`, `nextStart` | Read the playing state, pending scores or earliest available start. Status includes the last eight receipts. |
| `armBatch`, `queuedScore` | Commit a group of prepared scores or read a copy of a pending score. |
| `validate`, `arm`, `cancel` | Check the proposed sequence, install a prepared player or remove a waiting score. |
| `snapshot`, `revise`, `release` | Capture live state for an edit, change the score or finish on the current lead. |
| `delay` | Move delay parameters without replacing the running score. |

During a long turn, `status` refreshes the deck IDs that the current session can schedule against. A normal lead change can therefore proceed. Seeking or redirecting playback invalidates the old session. Validation returns an empty string on success. A seek can invalidate the result before the next command. For a failed command, inspect the returned message before asking for a new snapshot.

Source — [Selection](../Sources/FourFourRadio/Director/Selection.swift), [DJTurn](../Sources/FourFourRadio/Director/DJTurn.swift), [PassageOutput](../Sources/FourFourRadio/Studio/PassageOutput.swift), [Output](../Sources/FourFourRadio/Audio/Output.swift).

## 22. Deck display and stem levels

Hover over a track row for the detailed settings. The letters beside the track describe its active controls. The three bars show low, mid and high EQ settings. The separate peak meter measures the channel after its controls and before the master volume.

| Marker | Meaning |
| --- | --- |
| `HP` or `LP` | A high-pass filter reduces lows. A low-pass filter reduces highs. |
| `E` or `S` | Echo is going to the part’s own delay (`E`) or the shared delay (`S`). |
| `R` | The reverb send is open. This can be local or shared. |
| `SC` or `↓3` | A sidechain is connected. At 0.5 dB reduction or more the display shows the rounded reduction in dB. Hover for the trigger deck and exact reading to one decimal place. |
| `FX tail` | The source has ended. Its effect return still produces a signal. |

A filter or effect send must exceed 1% in magnitude for its channel marker to appear. The marker reports the current control position. Closing a send can remove its marker while repeats continue.

### Read the stem line

`D40 B0 V100R I100` means drums at 40%, bass muted, vocals at full level with reverb and instruments at full level. `E` after a stem value means an echo send. The numbers are linear gain percentages. A silent vocal passage can still show `V100`.

The whole deck can remain on one channel while the player adjusts its four stems. `stem_moves` supplies up to 64 moves per part. Each lane starts at full gain with both sends closed. Values change smoothly between moves, using the same clock as the deck.

The sampler on channel 5 can show several pads. Its small pattern display has 16 cells. The hit counter shows the current hit and the number of hits. A loop on a deck shows the current beat and loop length instead.

Source — [DeckStrip](../Sources/FourFourRadio/Interface/DeckStrip.swift), [DeckMonitor](../Sources/FourFourRadio/Studio/DeckMonitor.swift), [DeckStems](../Sources/FourFourRadio/Studio/DeckStems.swift), [DeckMonitorTests](../Tests/FourFourRadioTests/DeckMonitorTests.swift).

## 23. Stem mixing and the shared delay

### Separate and recombine the music

The local Demucs worker converts stereo audio to 44.1 kHz for inference. It converts the estimated drums, bass and vocals back to the source rate and frame count. It computes the instruments by subtracting the three estimates from the original. This preserves material the model did not assign to those three stems. A sound can still leak into the wrong stem.

For each stereo frame, `DeckStems.mix` finds the lowest of the four gain settings. Call this value `m`. It multiplies the original by `m`, then adds each stem multiplied by the difference between its own gain and `m`.

```text
dry = m × original + sum((gain − m) × stem)
```

With all four gains at 1 the original passes through. At `D40 B100 V100 I100`, the mix starts with 40% of the original and adds 60% of the separated bass, vocals and instruments. This reduces drums without changing the whole track’s bass EQ. Each stem follows the original deck’s pitch-preserving splice and loop seam.

### Send several decks to one delay

Set `shared:true` on each participating part. The player combines their echo sends, including individual stem sends, into one stereo input. Each deck controls its send level. The passage `bus` sets the delay time, feedback and repeat filter for all those sources. The reverb has a separate input on the same bus.

At 120 BPM the default half-beat delay repeats after 250 ms. Feedback starts at 0.36. Send a short vocal from deck 1 and close the send. If deck 2 sends a drum hit while that vocal repeats, both feed the same delay line. Changing the repeat filter affects the recirculating signal. The first repeat keeps its original tone.

Use `shape_delay` without `part` to change the shared delay. A return on one part ends with that part. A shared return can continue until the passage ends. The player fades the return over the final 3,840 frames, or 80 ms at 48 kHz.

Source — [DemucsWorker](../Sources/RadioBackend/DemucsWorker.py), [DeckStems](../Sources/FourFourRadio/Studio/DeckStems.swift), [PassagePlayer](../Sources/FourFourRadio/Studio/PassagePlayer.swift), [ChannelEffects](../Sources/FourFourRadio/Studio/ChannelEffects.swift).
