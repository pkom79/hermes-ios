# Hermes PK on iPhone

The Workspace layout keeps Chat, History, Agents and Tools within thumb reach. The keyboard and attachment picker temporarily take the place of the bottom controls. New Chat opens the workspace with the keyboard dismissed. Suggestions append editable text to the draft. The two recent conversations come from the active profile and full history stays available.

Use #FAFAFA and #090A20 for light and dark backgrounds, #2626DE for filled controls and outgoing messages, and lighter periwinkle for dark-mode links. Use the wing mark and a condensed Dynamic Type heading on the blue greeting panel. Keep the body in the iOS system font. The personal greeting uses the optional WORKSPACE_DISPLAY_NAME build setting. Keep names and credentials out of the shared source.

Use English for labels, permission prompts, errors and voice feedback. Preserve user content, server identifiers and provider names.

Profile avatars use the active server’s profile name as the identity, even when two agents share a title. Render the entire image inside a softly rounded square. Reserve the wing for Hermes branding and the default agent without a custom avatar. Pull down in Agents to reload changed images.

The Cobalt icon uses a white wing on a blue gradient. Tools → App → Opening screen selects Last chat (default), Workspace or Agents. Apply the choice only at launch. Notification and voice destinations take priority.

The workspace opens with Now: chats that need an answer first, then work in progress. Leave the section out when there is nothing to say. Every state is a fact with a time or a reason ("Waiting for your approval", "Not received", "Hermes restarted"), never a guess. When the connection drops, keep the last known content on screen and say why Hermes is unreachable and what to do.

A message always shows what became of it: Sending, Waiting to send, Queued, Not confirmed or Not received. Retry and Discard sit on the message itself. Queued messages stay visible and can be edited or cancelled.

Alerts name the agent and stay private by default. Approve once and Deny are the only choices on an alert. Siri, Shortcuts and the Share sheet always show the agent's name before anything is sent.

The microphone records an editable draft and never sends by itself. The waveform starts a voice conversation. During a run, Queue saves the next turn and Steer addresses the current run. Side chat asks separate questions about the main conversation. Approval cards take precedence over the generic waiting indicator. A stale control must never be retried automatically against a newer run.

During dictation the composer swaps its input row for Cancel, a live monochrome waveform, elapsed time and a cobalt confirmation button. Preparing and transcribing stay inline with Cancel available. A checkmark confirms transcription into the draft. The waveform button starts a separate voice conversation. Reserve error colors for real failures.

Start a side question from the plus menu in an open conversation. Show a horizontally scrolling Side chats row only for submitted questions belonging to the current chat. Each pill opens its own question in the side panel. The small dot means the reply is pending. Side chats are saved with their chat. One cut off by a lost connection says so and offers to ask again.

Keep voice mode visually unchanged. Warm up speech services while listening. For standard calls without a custom voice, prefer iPhone speech for the default Edge route. Volume steps clear interruption evidence while playback continues. Require a nonempty, non-echo transcript before stopping a running server turn.
