# dmgbuild settings for the disk image people download. scripts/make-dmg.sh
# passes app, background and icon with -D. Icon positions match the arrow
# drawn by scripts/dmg-background.swift.
import os.path

app = defines["app"]

# Uncompressed: make-dmg.sh compresses it afterwards.
format = "UDRO"
filesystem = "HFS+"

files = [(app, "ToneDown.app")]
symlinks = {"Applications": "/Applications"}
hide_extension = ["ToneDown.app"]
icon = defines["icon"]

background = defines["background"]
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
# 640 by 400 inside, plus Finder's title bar.
window_rect = ((200, 160), (640, 432))
default_view = "icon-view"
show_icon_preview = False
arrange_by = None
icon_size = 128
text_size = 13
label_pos = "bottom"
icon_locations = {
    "ToneDown.app": (170, 200),
    "Applications": (470, 200),
}
