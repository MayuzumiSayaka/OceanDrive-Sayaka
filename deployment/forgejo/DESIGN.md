# Ocean Drive Git banner

Operate mode: extend the existing Forgejo Git interface rather than replacing it.
The root opens the Ocean Drive repository. A compact banner above Git navigation
identifies Ocean Drive by SpaYco and provides a direct Windows download and release
notes. Preserve native source browsing, account access, issues and release pages.

Inherit the established dark and GTA-pink identity: ink background, light text,
muted pink attribution, and a single solid-pink download button. Reuse the
launcher icon. Use the Git interface's existing typeface, explicit text labels,
visible keyboard focus, and a full-width download button on narrow screens.
The banner makes no gameplay or performance claims. Download content comes from
the published release; game files are never included.

The banner uses Forgejo's supported custom header/body template slots, scoped
CSS and a dedicated asset route. No third-party scripts or image services are
needed. `/download` serves a publisher-controlled `downloads/latest.zip` alias;
its response must not be cached as an immutable versioned archive.
