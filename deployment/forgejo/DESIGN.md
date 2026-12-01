# Ocean Drive Git banner

Operate mode: extend the existing Forgejo Git interface rather than replacing it.
The root opens the Ocean Drive repository. A compact banner above Git navigation
identifies Ocean Drive by SpaYco and provides a direct Windows download and release
notes. Preserve native source browsing, issue reading and release pages. Account
access and public writes are unavailable. Keep deployment details out of public copy.

Inherit the established dark and GTA-pink identity: ink background, light text,
muted pink attribution, and a single solid-pink download button. Reuse the
launcher icon. Use the Git interface's existing typeface, explicit text labels,
visible keyboard focus, and a full-width download button on narrow screens.
The banner makes no gameplay or performance claims. Download content comes from
the published release; game files are never included.

The banner uses Forgejo's supported custom header/body template slots. Shared
Forgejo theme tokens extend ink/plum surfaces and pink controls across source,
diffs, menus, releases and Markdown; semantic diff and syntax colors remain.
The branded header replaces the global Explore/Help/Sign in navigation. Hide
disabled Watch/Star/Fork actions; preserve repository tabs, anonymous HTTPS clone
controls and an explicit Source ZIP link. Focus, selection, caret and scrollbars
share the palette. Native responsive repository layouts remain intact.

CSS uses a dedicated asset route. No third-party scripts or image services are
needed. `/download` redirects to the latest signature-verified Git release ZIP;
its response must not be cached as an immutable versioned archive.
