# Notes

Notes is a portable macOS app for live English transcription and Russian translation. It processes microphone and system audio on the Mac using Apple Speech and Apple Translation.

## Run

1. Open [Notes-1.2.zip](artifacts/Notes-1.2.zip) on GitHub and choose **Download raw file**.
2. Extract the ZIP and open **Notes.app** on a Mac with Apple silicon and macOS 26 or later.
3. In **Configuration**, choose the save folder. Select **Start**, allow microphone and system audio access, then select **Stop** and **Save** to export a session.
4. Enter an optional title. Notes creates a dated folder containing the MP3 and TXT files, both named after the folder.

macOS may download Apple language assets on first use. This is an ad-hoc signed development build. If a previous Notes build already has capture permission, use **Privacy & Security → Screen & System Audio Recording** to grant permission to the current copy, then quit and reopen it.

## Build from source

On an Apple silicon Mac with Xcode or Apple Command Line Tools that include the macOS 26+ SDK, run:

```sh
./scripts/build.sh
```

The app and ZIP appear in `build/`. The build compiles the included [LAME](https://lame.sourceforge.io/) source for MP3 encoding. Its license and build notice are in [third_party](third_party/).

To test transcription, translation and export with a synthetic sample:

```sh
./scripts/smoke-test.sh
```
