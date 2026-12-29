# DJ Harness

DJ Harness lets a language model play a live DJ set from your music library on macOS. Describe the set you want, then change direction while the music plays.

> Play an hour of Detroit house. Give the percussion room to build.
>
> Take the rhythm of those hi-hats and play it on a rimshot over the next record.

The model can search your collection, cut samples, rehearse transitions and revise an arrangement. Your Mac keeps time, mixes four decks and runs a sampler on channel 5. Playback continues while the model plans the next mix. Notes and track pairings stay with your library when you switch models.

## Build and play

Use macOS 14 or later and a Swift toolchain with Swift Testing. Run the build script from the repository root.

```sh
sh Scripts/build-app.sh
```

The script builds and signs the app locally, verifies the signature and runs a self-test with generated audio. Open the app at the path it prints.

1. In **Settings → Music source**, choose an audio folder or a rekordbox XML export. For direct, read-only access to `master.db`, supply your own database key and select **Save in Keychain**.
2. In **Settings → AI model**, connect OpenAI or Anthropic, choose a model and click **Apply**. Review [privacy and costs](#privacy-and-costs) before your first request.
3. In **Settings → Playback**, select your output device. Enable **Use analysed mix points** for multi-deck arrangements, rehearsals and sampling.
4. Send a request in chat. Open **Activity** to follow the model’s searches, auditions and mixing decisions.

To refresh your library during playback, use **Re-sync rekordbox** or **Rescan folder**. For XML, export to the same file first.

## Privacy and costs

The provider can receive your messages, track details and saved notes. Your database key stays on the Mac. Only GPT-6.3 Astra with an OpenAI API key can receive audio excerpts. Set **Music clips per turn** to **Off** to keep audio local.

For models with known pricing, the default budget is an estimated US$2 per rolling hour. Chat, track selection and research share it. Actual charges can differ. Check **Activity → Chat usage** for estimates. Local playback works without model calls.

## Explore the project

- [Architecture and technical reference](Documentation/TechnicalReference.md) · [DJ prompt](Sources/FourFourRadio/Director/DJTurn.swift) · [Tool definitions](Documentation/tool-schemas.json)
- [Two-deck example](Documentation/TechnicalReference.md#8-worked-example-with-two-decks) · [Sampler and sequencer](Documentation/Groovebox.md)
- [Optional stem separation](Documentation/TechnicalReference.md#optional-stem-separation) · [Recording and set review](Documentation/TechnicalReference.md#13-recording-and-performance-review) · [Run the tests](Documentation/TechnicalReference.md#16-build-test-and-extend)

[MIT license](LICENSE) · [Third-party notices](NOTICE)
