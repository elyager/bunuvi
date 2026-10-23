# Using Bunuvi

- One compact menu bar panel for setup and everyday use. No Dock icon or welcome wizard.
- Two shortcut buttons in the main menu. Click a shortcut to change it; press Escape or close the
  panel to cancel. Hands-free shortcuts need a modifier plus another key.
- Reset shortcuts from the main menu. Settings reveal dictation mode, language,
  and speech model. Controls are locked
  while dictation is busy.
- Choose **Dictation → Live streaming** in Settings to update text directly in the
  focused field while you speak. **English** and **Español** use Apple's on-device
  SpeechTranscriber (macOS 26+); **Mixed Spanish / English** uses the full-quality
  Nemotron 3.5 ASR Streaming 0.6B model through the existing MLX runtime.
  Missing speech assets download when the mode/language is selected. The selected
  model for **After recording** stays saved separately. In live mode, either
  shortcut toggles recording: press once to start and again to stop; releasing
  the key does not stop it.
- Live insertion uses Accessibility range replacement when the editor exposes
  readable text and a writable selection. Other editors use keyboard selection
  and paste to revise only Bunuvi's previous words. That fallback cannot verify
  the editor's text and waits for paste before restoring the clipboard.
  Rapid updates are serialized and coalesced to the newest hypothesis. It keeps
  recording while you edit, press Enter, or move between apps and input fields.
  Those interactions commit the previous words and start a fresh insertion range
  at the new cursor. Only new speech follows you; earlier words are not replayed.
  While typing or without a focused input, recognition continues without inserting
  text. The final full transcript remains available in Bunuvi to copy.
  Both modes stop automatically after two minutes.
- A small listening indicator appears while recording. The latest result can be
  copied from the panel; there is no transcript history.
- Audio is transcribed locally using **Parakeet Ultra** by default, or
  **Qwen3-ASR 1.7B (8-bit)** for the alternate batch model. Both support automatic
  language detection and English/Spanish hints. Existing selections for retired
  models fall back to Ultra; an existing Qwen preference stays selected.
- Text is pasted into the focused text field and the previous clipboard is
  restored. If no text field is focused, the result stays on the clipboard for
  manual pasting.
- Edit the inserted text normally to teach Bunuvi recurring corrections. For two
  minutes after dictation, it watches the exact inserted region when Accessibility
  exposes it, learning small substitutions after three seconds without changes.
  Starting another dictation ends that observation. If the app cannot expose its
  text, copy the full corrected dictation again in the same app within two minutes.
  Clipboard learning requires unchanged words for context; single-word dictations
  can be corrected in accessible fields or the menu editor instead.
- **Dictionary…** shows locally saved rules and lets you remove them or disable
  learning. Saved rules apply before insertion with every speech model. Deletions,
  numeric changes, and broad rewrites are ignored; ambiguous edits may be skipped.
