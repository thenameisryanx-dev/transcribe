# Hearsay

A Mac app that turns lecture recordings (audio or video) into text transcripts or subtitles, using OpenAI's transcription models.

## Features

- **Transcribe**: drop in a recording and get a `.txt` transcript. Long recordings are split into chunks and transcribed in parallel.
- **Speaker labels**: mark who is speaking (not available with GPT-4o Mini Transcribe).
- **Subtitles**: write an `.srt` file, and optionally a copy of the video with the subtitles built in (for players like QuickTime).
- **Context and keywords**: give the model the topic and tricky names or terms so it spells them right.
- **Tracks**: view, reorder, retag or remove a video's audio and subtitle tracks, or add subtitle files to it.
- **Listen**: paste text or open a PDF, Word document, HTML or text file and hear it read aloud on your Mac, with each word highlighted as it's spoken. Click any word to jump to it. Nine voices, ten languages, 0.75× to 4× speed without the voice changing pitch. It runs on-device (Qwen3-TTS for the voice, Qwen3-ForcedAligner for word timing, Qwen3-ASR to listen back and remake any sentence that comes out wrong), so it's free and works offline after a one-time 6.2 GB download.
- **Runs**: a history of past transcriptions, with status, logs and output files.
- **Updates**: the app checks for new versions on launch and offers a download.

## Install

1. Download the `.dmg` for your Mac from the [latest release](https://github.com/thenameisryanx-dev/transcribe/releases/latest). Use `arm64` for Apple Silicon (M1 and later).
2. Open it and drag **Hearsay** into **Applications**.
3. Open the app. The app is not notarized by Apple, so macOS blocks the first launch:
   - Click **Done** on the "could not verify" dialog.
   - Open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to Hearsay.
   - Enter your password. After this the app opens normally.
4. Enter an [OpenAI API key](https://platform.openai.com/api-keys) when asked. You can save it in the macOS keychain so you only enter it once.

Requires macOS 15 or later on an Apple Silicon Mac. Nothing else needs to be installed: FFmpeg ships inside the app, and Listen downloads its voice the first time you press Play.

## Cost

Transcription is billed by OpenAI to your API key, per minute of audio. The model menu in the app shows each model's price.

## Where files go

- Transcripts and subtitles are saved to your Downloads folder by default. You can change the folder in the app.
- Hearsay was called Lecture Transcribe before 1.7.0, so its folders keep that name and an update from an older version keeps your history, settings and downloaded voice.
- Temporary audio chunks go in `~/Library/Caches/LectureTranscribe`.
- Listen's voice models (about 6.2 GB) go in `~/Library/Application Support/LectureTranscribe/SpeechModels`, and the speech it has already read in `~/Library/Caches/LectureTranscribe/listen_audio` (removed after a month unheard). Settings ▸ Listen shows both and can delete them.
- If a run fails or you cancel it, the chunks that finished are saved there too. Run it again (or click **Re-run** in Runs) with the same settings and only the unfinished chunks are sent, so you aren't charged twice. Saved chunks are deleted once the run succeeds, or after 7 days.

## For developers

- [CONTRIBUTING.md](CONTRIBUTING.md): run the app from source and test changes.
- [ARCHITECTURE.md](ARCHITECTURE.md): how the app is put together.
- [DISTRIBUTION.md](DISTRIBUTION.md): build the DMG and publish a release.

## Credits

The app bundles [FFmpeg](https://ffmpeg.org), licensed under the [GNU GPL v3 or later](https://www.gnu.org/licenses/gpl-3.0.html). Each release's notes link the matching FFmpeg source code.
