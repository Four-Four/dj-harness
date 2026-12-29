# DJ Harness sampler and drum machine

Enable **Settings → Playback → Use analysed mix points** to give the model access to `groovebox`. A model can work on an instrument while the current record plays. The Mac renders the sound locally. Creating, inspecting, revising and previewing an instrument leave the queue alone.

A useful request in chat is “Take a short metallic sound from the drums on the current track. Build a swung percussion loop around it. Try two versions against the next record and keep the better one for later in the set.”

## Make a sound

Call `groovebox` with `{}` to list instruments and voices. Call it with a name and a patch to create a reusable one-shot. The result includes a key. The names in angle brackets below stand for returned keys and library IDs.

```json
{"name":"Low rim","patch":{"voice":"rim","start_hz":700,"hz":410,"decay_ms":110,"drive":0.15}}
```

A lane can use any of the nine voices directly. Choose `kick`, `snare`, `clap`, `hat`, `open_hat`, `shaker`, `rim`, `tom` or `noise`. Each voice has its own default sound. A patch can override the final frequency (`hz`), initial frequency (`start_hz`), pitch sweep time, attack and decay (`sweep_ms`, `attack_ms`, `decay_ms`), noise mix, low-pass cutoff (`cutoff_hz`) and drive. The noise and drive controls range from 0 to 1.

The sampler rejects the old `bell` and `tone` presets, melodies played on synthetic kicks, rims or toms, and generated hits dominated by a steady sine tone. The checks also apply to saved patches when the player prepares them again. Replace a rejected sound with a percussion or instrument cut. The DJ brief also asks the model to avoid toy keyboard sounds in recorded samples.

For an original oscillator, supply one cycle as 4–128 equally spaced values in the range −1 to 1. The player interpolates between values, including the wrap back to the first point.

```json
{"name":"Soft wood","patch":{"wave":[0,0.9,0.46,0.35,0,-0.9,-0.46,-0.35],"hz":330,"start_hz":640,"sweep_ms":28,"noise":0.25,"decay_ms":160}}
```

The model can also send an original one-shot in the tool arguments. Supply only `pcm16` and `sample_rate` inside `patch`. Use base64-encoded mono, signed 16-bit little-endian PCM without a file header. The rate is 8,000–48,000 Hz. The minimum length is 20 ms. The maximum is 8,192 samples, about 341 ms at 24 kHz. Model output limits may be lower. A patch or single cycle usually takes far fewer tokens. DJ Harness accepts no file paths, download URLs or executable code here.

For a local sound, call `sample_bank` with a recording ID and crop. Omit `stem` to take the full mix. A stem must already be available. Use `request_stems` to prepare [different versions](TechnicalReference.md#alternative-separators-on-apple-silicon) and `compare_stems` to audition them at the same source time. Add the chosen `stem_set` key beside `stem` in the cut. Omit the key to use the default stems. The saved pad retains the choice.

```json
{"name":"Tick","id":"<recording>","stem":"drums","start_seconds":42.15,"seconds":0.15}
```

## Build and edit a pattern

Send up to twelve named lanes to `groovebox`. Each lane plays one sound. Here the model combines the two saved sounds with two built-in voices.

```json
{
  "name":"Metal",
  "beats":8,
  "bpm":126,
  "swing":0.34,
  "lanes":[
    {"name":"rim","sound":"<rim key>","grid":".... X... ..3. x...","gain":0.5},
    {"name":"tick","sound":"<tick key>","hits":[{"beat":1.5,"velocity":0.6},{"beat":6.75,"pitch":-3,"reverse":true}],"pan":-0.3},
    {"name":"open","sound":"open_hat","grid":"..x. .... ..x. ....","choke":"hats"},
    {"name":"closed","sound":"hat","grid":"...4 ..x. ...3 ..X.","choke":"hats","gain":0.35}
  ]
}
```

- A pattern runs for 1–16 beats. The defaults are 4 beats and 120 BPM. BPM sets the preview tempo. At composition, the player places the hits at the actual lead tempo and keeps their pitch. Each lane retriggers its own sound. Use separate lanes for overlapping notes. The loop boundary ends the sound with a short ramp.
- In a grid, `.` or `-` is a rest, `x` a normal hit, `X` an accent and `1` through `9` increasing velocities. Spaces and bars are optional. Each cell defaults to a sixteenth note. Set `step_beats` to change the interval. The grid repeats for the length of the pattern. A lane can set a different `repeat_beats`. Use up to 128 cells and 64 hits per cycle.
- For exact timing, replace the grid with `hits`. Give increasing beat offsets from zero. Use `repeat_beats` to repeat these events. Each event supports the existing sampler controls for pitch, velocity, reverse, gate, independent duration, note relative to a lane root, and cycle range. `from_cycle` includes its starting cycle. `until_cycle` excludes its ending cycle. Copy or adapt timing and velocities from `sample_bank` with `groove_key` and the source BPM.
- Swing 0–1 delays offbeat sixteenths by up to 1/12 beat. Lane gain defaults to 0.7 and pan to centre. A shared choke name lets one lane stop another, as a closed hi-hat stops an open one. Avoid simultaneous hits in the same choke group.
- The host trims the assembled pattern only if its peak exceeds 0.88. It returns the peak and number of distinct onset times. These measurements cannot tell the model how a pattern sounds against the records.

Inspect with `{"based_on":"<pattern key>"}`. To make a variation, replace whole lanes by name, remove named lanes or change the pattern settings. Every edit gets its own key. The first version stays available. The same method accepts changes to individual synthesizer fields on a patch.

```json
{"based_on":"<pattern key>","name":"Metal break","remove":["open"],"lanes":[{"name":"closed","sound":"shaker","grid":"..x. ...4","gain":0.4}]}
```

## Rearrange a sampled phrase

Give `sample_bank` a track ID, a name, a start time and a beat count. The first cut snaps to the nearest grid beat. Without a grid the tool uses the cue and estimated tempo. Use `seconds` for a cut without snapping.

```json
{"id":"<recording>","name":"Voice","start_seconds":42,"beats":4,"slice_beats":0.5}
```

This cuts eight half-beat pads. A batch can contain up to 16 pads and 16 seconds of audio, with at most eight seconds per pad. Pass the returned `slice_set` as the lane sound in `groovebox`.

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

## Check pitch and timing

Use `sample_bank` with `check_key` to run the playback renderer locally. Use `hear_key` in place of `check_key` to send the processed audio when the session permits it.

```json
{"check_key":"<cut key>","bpm":122,"hit":{"beat":0,"pitch":4}}
```

At +4 semitones a 2.182-second cut plays in 1.732 seconds by default. Add `"keep_duration":true` to hold the original length or `"duration_beats":4` to fit the cut to four beats at 122 BPM. A gate trims the result. The preview uses the same pitch, time, gate and reverse processing as the sequencer. Use a single hit at beat zero. A pattern key with only `bpm` rebuilds its lanes at that tempo.

For an exposed vocal, start within two semitones and about 4% of its natural length. For sustained deck parts, try tempo changes within 3% first. These are listening suggestions. The full ranges remain available. `tuning_checks` includes the lane and source key for risky hits inside a pattern. A stem cut also reports its level relative to the source mix and, when measurable, its correlation with the remaining signal. These values cannot establish separation quality by themselves.

To test a four-beat cut at 125 BPM, use `{"check_key":"PAD","bpm":125,"repeat_beats":4}` with the returned key. A two-second sample loses its last 80 ms when it repeats every 1.92 seconds. The report estimates the time cut off or the gap before the next hit. Silence inside the sample is separate. Add `"hit":{"beat":0,"duration_beats":4}` to compare a version that fits the whole phrase without changing pitch. With audio enabled, `hear_key` and the same repeat settings send up to one second on each side of the first repeat. To use that version, include the same repeat and hit in the sampler part.

## Compare layers

`layer_checks` in a draft suggests places where several musical parts have high fader settings. Use `check_handoff` for a local measurement or `rehearse_passage` to hear the same window. Try the complete mix first. Repeat with a pad muted.

```json
{"passage":"<draft>","beat":176,"seconds":8,"mute_parts":[5]}
```

Part numbers start at 1 in the draft. Part 5 can be on any deck. `mute_parts` removes those signals from the mix, shared effects and sidechain triggers. `solo_parts` retains the original sidechain triggers. Both operate on a rehearsal copy.

The `midrange` report lists the parts that overlap most strongly in a half-second window and their approximate RMS levels in dBFS, in matching order. It measures 250 Hz to 4 kHz after channel processing and before shared effects. It counts parts above −40 dBFS and within 12 dB of the loudest. A pad counts as one part even when several lanes play.

To remove a layer, use `compose_passage` with `{"based_on":"<draft>","remove_parts":[5]}`. To replace one pad, send `based_on`, `replace_part` and a `parts` array containing one complete channel 5 part. Sending replacement parts for deck 5 without `replace_part` replaces all pads on that deck.

## Preview, schedule and recall

For an audio-capable session with an allowance, `sample_bank` accepts `{"hear_key":"<pattern key>"}`. It sends up to 12 seconds. Optional `start_seconds` and `seconds` select a shorter window relative to the pad. Clip cost rounds up to a whole second. Creating and using a pattern work without audio access.

Include the pattern in `compose_passage` alongside a lead. The key alone repeats it until the end of the part. Explicit sampler hits let the model retrigger or transform the whole pattern. A pattern uses one of the four simultaneous pads on channel 5. Each pad has its own mix controls. A sidechain triggered by channel 5 uses their combined signal. Put an independent master cut or a second pattern on its own pad.

```json
{"parts":[
  {"deck":1,"id":"<lead>","start":0,"end":32,"cue_seconds":60,"lead_beat":0},
  {"deck":5,"start":8,"end":24,"sampler":{"key":"<pattern key>"},"moves":[{"beat":8,"gain":0.23},{"beat":20,"gain":0.35},{"beat":24,"gain":0}]}
]}
```

Use `rehearse_passage` to listen in context. Use `schedule_passage` for a prepared passage on the current queue, `choose_tracks` with `use_passages` for new leads, or `revise_passage` to add a layer at a future beat of a running passage. The deck display shows the pattern name, lanes, current bar’s steps and onset counter.

The bank keeps the last 64 pads, including cuts, patches and patterns. Save a key or passage with `repertoire` for longer-term use. A pattern stores the patch settings and the identity, file version and crop of each local source. A local recording or stem must still be available and unchanged. PCM sent directly as a patch stays in the recipe. The model can recall and edit a pattern after the original pads leave the bank.

## Reuse the rhythm of a recording

Cut four beats with `sample_bank` and replace `PAD` with the returned key. This `groovebox` pattern plays the high percussion’s rhythm twice on a rimshot.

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

`min_velocity` removes quieter hits. To play the same rhythm on a hi-hat, use `{"based_on":"PATTERN_KEY","lanes":[{"name":"top","sound":"hat"}]}` with the returned pattern key.

## Change one rhythm into another

Use `sample_bank` to cut a phrase of up to eight seconds. A cut made with `beats` carries its length in beats. If the cut was made in seconds, supply its source BPM inside `groove`. Keep each returned key. These two calls to `groovebox` create equal-length patterns.

```json
{"name":"A","beats":4,"lanes":[{"name":"top","sound":"rim","groove":{"key":"PAD_A","band":"high","min_velocity":0.45}}]}
```

```json
{"name":"B","beats":4,"lanes":[{"name":"top","sound":"hat","groove":{"key":"PAD_B","band":"high","gate":0.15}}]}
```

A lane can use a preset voice, a patch or a library cut. The low and high filters measure energy in a band. One instrument can trigger both. Use `sample_bank` with `groove_key`, `band` and `summary_only:true` to inspect counts. Omit `summary_only` to inspect the timing and velocity of each hit. The detector works in 2 ms steps and keeps at most 64 strong attacks. Groove hits already carry their timing and ignore the pattern swing control.

Use the two resulting pattern keys to build a third pattern.

```json
{"name":"Exchange","based_on":"KEY_A","morph_to":"KEY_B","cycles":8,"bpm":125}
```

This example lasts 32 beats. The engine matches events with the same lane name and nearest sixteenth. Each matched group changes in one cycle. Unmatched hits disappear or enter. The exchange starts on subdivisions and leaves the main beats until later. Original hit times stay intact. A usable pair needs at most 12 lanes in total, with grids, hits or grooves. Slice orders are separate. The output can span 3–32 cycles and at most 64 beats or 40 seconds. Schedule one complete pass if the first pattern should stay out after the change.

## Reuse the result

The following commands refer to keys returned by earlier calls. For a new version of a pattern, send `groovebox` with `based_on` and a lane containing only its name and replacement sound. To keep a rhythm without audio use `repertoire`.

```json
{"action":"save","name":"Pickup","key":"PAD_A","groove_only":true,"band":"high"}
```

Pass the returned item ID to a new lane as `"groove":{"item":"ITEM_ID"}`. To keep a complete arrangement save its passage ID. On recall, use the new draft ID with `compose_passage`.

```json
{"based_on":"DRAFT","edits":[{"part":2,"sample_key":"NEW_PAD","transpose":2}]}
```

Part numbers start at 1. The edit keeps the beat positions, EQ and sends. Transposition preserves duration and rejects a resulting pitch outside ±12 semitones. Apply it to the sounds intended to move in pitch. Transposing an entire drum pattern also shifts its drums.

## Capture the last few beats

Read `recent_master.channel_ranges` from `sample_bank`. Choose a range entirely inside one available interval. For example, the following call captures decks 2 and 5 together if the four beats starting at beat 124 are available.

```json
{"name":"Two layers","master_beat":124,"beats":4,"channels":[2,5]}
```

Select `[6]` for the shared effects return. The individual deck signals include their own insert effects. The shared return can contain contributions from several records. Omitting `channels` captures the actual master. These are temporary pads. Save one to the repertoire to keep the sound after the session ends.
