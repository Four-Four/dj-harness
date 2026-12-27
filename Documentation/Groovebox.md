# DJ Harness sampler and drum machine

Build 113 adds `groovebox` to the DJ tools when **Use analysed mix points** is on. A model can work on an instrument while the current record plays. The Mac renders the sound locally. Creating, inspecting, revising and previewing an instrument leave the queue alone.

A useful request in chat is “Take a short metallic sound from the drums on the current track. Build a swung percussion loop around it. Try two versions against the next record and keep the better one for later in the set.”

## Make a sound

Call `groovebox` with `{}` to list instruments and voices. Call it with a name and a patch to create a reusable one-shot. The result includes a key. The names in angle brackets below stand for returned keys and library IDs.

```json
{"name":"Low rim","patch":{"voice":"rim","start_hz":700,"hz":410,"decay_ms":110,"drive":0.15}}
```

A lane can use any of the eleven voices directly. Choose `kick`, `snare`, `clap`, `hat`, `open_hat`, `shaker`, `rim`, `tom`, `bell`, `tone` or `noise`. Each voice has its own default sound. A patch can override the final frequency (`hz`), initial frequency (`start_hz`), pitch sweep time, attack and decay (`sweep_ms`, `attack_ms`, `decay_ms`), noise mix, low-pass cutoff (`cutoff_hz`) and drive. The noise and drive controls range from 0 to 1.

For an original oscillator, supply one cycle as 4–128 equally spaced values in the range −1 to 1. The player interpolates between values, including the wrap back to the first point.

```json
{"name":"Soft wood","patch":{"wave":[0,0.9,0.46,0.35,0,-0.9,-0.46,-0.35],"hz":330,"decay_ms":160}}
```

The model can also send an original one-shot in the tool arguments. Supply only `pcm16` and `sample_rate` inside `patch`. Use base64-encoded mono, signed 16-bit little-endian PCM without a file header. The rate is 8,000–48,000 Hz. The minimum length is 20 ms. The maximum is 8,192 samples, about 341 ms at 24 kHz. Model output limits may be lower. A patch or single cycle usually takes far fewer tokens. DJ Harness accepts no file paths, download URLs or executable code here.

For a local sound, call `sample_bank` with a recording ID and crop. Omit `stem` to take the full mix. A stem must already be available. The model can use `request_stems` when local stem separation is configured.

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
