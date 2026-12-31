# LAYR UI/UX design direction

LAYR is a Windows WinForms keyboard utility, not a mobile app. Design principles are adapted from [UI/UX Pro Max](https://github.com/nextlevelbuilder/ui-ux-pro-max-skill) (desktop-neutral accessibility, interaction, state clarity and performance) and [Liquid Glass prompt guide](https://liquidglassdesign.com/blog/liquid-glass-prompt), with the user's violet/orange glass reference. The installed environment does not contain the full Pro Max CLI, and it has no WinForms-specific stack; the published rules and relevant design references were reviewed directly instead.

## Visual system

- Use neutral violet-tinted surfaces; reserve purple for primary actions, warm orange for waiting, green for confirmed state, red for failures.
- Light: background #F8F6FC, card #FFFFFF, text #1F1B27, muted #676072, primary #5B39B7, on-primary white.
- Dark: background #17141E, card #292433, text #F5F2FA, muted #B9B4C1, primary #C1ADFF, on-primary #22193C.
- The light/dark card text and state pairs have calculated contrast ratios above 4.5:1; primary-action text also meets that target. High contrast uses Windows system colors.
- Keep the status card opaque and readable. Glass is reserved for the transient brightness control: thin rim, substantially clear center, low tint, subtle bounded edge refraction and dispersion. The optical mode samples a small window area only when explicitly selected; it is not the native system brightness OSD.

## Interaction

- Separate screen status from shortcut status: never report an active keyboard filter as an active shortcut set.
- Make recovery reachable with the mouse; use native button semantics and at least 44 design units in main dashboard action height.
- Preserve original connection restrictions, conflict validation, and emergency pause; recovery does not enable shielding.
- Prefer useful action hints over repeating status. Keep the interface usable without decorative motion. No new runtime dependencies or external background capture.
- Brightness supports click/drag, existing keyboard alternatives, live coalesced writes, and confirmed readback. No hardware write occurs in preview mode.

## Validation

Windows CI checks real control bounds, target heights, contrast, recovery state, glass rendering and pixel geometry. Mixed-DPI visual inspection, real hardware readback, and accessibility technology testing require a Windows hardware session; don't describe those as verified until performed.


## 4.1.17 brightness redesign

The guide distinguishes an actual refracted backdrop from frosted blur. The glass is thin, with a clear centre, one directional upper rim highlight and restrained dispersion. The redesigned 360 × 74 DIP control places labels above a 304 DIP interactive track. The default clear layer uses real per-pixel compositor opacity (no captured desktop), while the explicit optical option applies a local one-shot lens; its image is not a live backdrop. An opaque fallback protects system accessibility preferences. Track thickness is independent of material (4–18 DIP), and adjusting it during preview redraws existing artwork without capturing again. After clicking the actual slider, the panel persists until its close control or safety dismissal; hovering also pauses the ordinary eight-second timeout.


## 4.1.18 adjustable glass height

Panel height (48–100 DIP) is independent from track thickness. The narrow layout reflows into a single row; text and icon geometry are not vertically squashed. The standard and tall layouts use two rows. A small, lightly shaded glass disc houses a custom sun glyph, while an inset, translucent rail and a flattened rounded lens thumb replace the dark solid progress block and detached circular thumb. Actual desktop samples are discarded on geometric change: no private pixels are stretched or automatically recaptured. Synthetic artwork may be regenerated. Preview remains open while settings are open.


## 4.1.19 configurable controls and hover lifecycle

The default is an understated fluid rail without a protruding thumb, with slim-grip and glass-capsule alternatives. The custom outline sun has no decorative medallion; a solid sun or no icon is selectable. Corner radius is independent of height and is clamped to the actual glass boundary. The analytic optical distance field and hover containment follow the rounded shape. The floating control fades after the chosen 2–10 second idle duration (default 5); pointer hover and drag renew the timer, and leaving begins a fresh countdown, without permanent pinning. A real desktop texture is discarded when height or radius changes; synthetic sample art can safely be regenerated. Separate appearance controls from optical tuning in the settings layout.


## 4.1.20 fine adjustments and supplied icons

Use the supplied outline and filled sun alpha masks, tinted black or white for contrast. Clear mode samples only nine local icon-area colors while hidden and composites the glass tint for contrast; optical mode uses its already-rendered texture. No extra desktop bitmap, storage or network. On failure or opaque/high-contrast surfaces, fall back to theme/system colors. Preserve the actual hit area for the 1 DIP rail and 34 DIP body, independent radius down to zero, and allow tenths of a second idle timing (0.3–10 s; 1.2 s default). The older 5 s default migrates, other custom delays are retained.


## 4.1.21 brightness input and truthful feedback

Brightness-only auto-repeat, exact calibrated Fn action keys, single-flight hardware writes, a bounded same-direction coalescing buffer and latest-direction replacement prevent stale pending work. On uncertain readback, clear pending input, briefly cool down, and do not show an unconfirmed target. A repeated burst checks the last confirmed endpoint and raw level; confirmation requires two exact samples. DDC 100% is reserved for its raw maximum. Other actions, screenshot and distinct gestures retain non-repeat semantics.
