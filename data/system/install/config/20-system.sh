#!/bin/bash

helpers::log::info "Configuring system"

for entry in "$VIBRANIUM"/data/system/extras/etc/*; do
	if ! [[ -e "$entry" ]]; then
		continue
	fi

	helpers::copy "$entry" "/etc/${entry##*/}"
done

helpers::write_file /etc/polkit-1/rules.d/50-vb-udisks2.rules << EOF2
// vim:ft=javascript
// This file was created by Vibranium install scripts.
// ///////////////////////////////////////////////////
//
// Mount internal drivers without sudo prompt.
// Source: https://forum.manjaro.org/t/stable-update-2024-01-13-kernels-systemd-qt5-mesa-dbus-firefox-thunderbird/155007/123

polkit.addRule(function(action, subject) {
    if (action.id.indexOf("org.freedesktop.udisks2.") == 0 && subject.isInGroup("wheel")) {
        return polkit.Result.YES;
    }
});
EOF2

for entry in "$VIBRANIUM"/data/system/extras/usr/local/bin/*; do
	if ! [[ -e "$entry" ]]; then
		continue
	fi
	dest="/usr/local/bin/${entry##*/}"
	helpers::copy "$entry" "$dest"
done

polkit_rule="$VIBRANIUM/data/system/extras/usr/share/polkit-1/actions/io.github.shvedes.vibranium.su-bridge.policy"
helpers::copy "$polkit_rule" "/usr/share/polkit-1/actions/"

# udev and other filesystem-mirrored helpers under data/system/extras/usr.
for tree in share lib; do
	src_root="$VIBRANIUM/data/system/extras/usr/$tree"
	[[ -d "$src_root" ]] || continue
	while IFS= read -r -d '' entry; do
		rel="${entry#"$src_root"/}"
		helpers::copy "$entry" "/usr/$tree/$rel"
	done < <(find "$src_root" -type f -print0 | LC_ALL=C sort -z)
done
