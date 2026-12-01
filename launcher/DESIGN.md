# Ocean Drive launcher

## Purpose and direction

Operate mode. The user chose a clean gaming dashboard, with Play first and settings
in separate pages. Preserve the existing Ocean Drive wordmark, icon, dark palette,
GTA pink accent, SpaYco attribution, and native Windows controls.

## Layout

At 96 DPI, use a 1000 by 740 client area: a 208-pixel navigation rail, a title
and explanatory subtitle above the page, and a persistent footer with status and
the primary Play game button. Navigation separates Play, Graphics & system,
Files, and Updates. Controls and credits are directly accessible from the rail.
Graphics is scrollable; the other daily pages fit without scrolling at 96 DPI.
The existing display-scaling code scales once and makes oversized windows scroll.

## Visual system

Reuse Theme.Back, Theme.Panel, Theme.Text, Theme.Dim, and Theme.Accent. Pink marks
the selected page and primary available actions. Disable unavailable actions with
muted text and a neutral surface. Use Segoe UI for native interface content and
the established Bahnschrift wordmark only for branding. Text labels carry meaning
without ornamental icons, invented performance metrics, or decorative motion.

## Behavior

Settings save automatically. Keep the real game-folder state and selected setup
on Play. Separate optional advanced switches at the end of Graphics. Preserve
native keyboard focus, tab navigation, high-DPI scaling, and standard dialogs.
Updates display installed/available versions, release notes, progress, errors,
cancellation, and an editable trusted feed. Checking never prevents Play; file
installation requires the game to be closed.
