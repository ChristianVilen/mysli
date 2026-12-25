# The Finder layout, for dmgbuild. make.sh gives `app` (a stand-in Mysli.app) and `background`.
# dmgbuild copies the picture to .background.png. The layout holds that name, so scripts/notarize.sh uses it too.
files = [defines["app"]]
symlinks = {"Applications": "/Applications"}
background = defines["background"]
filesystem = "APFS"
window_rect = ((200, 400), (660, 440))
icon_size = 128
text_size = 13
# Keep these in sync with the halo and the bowl in page.mjs.
icon_locations = {"Mysli.app": (142, 226), "Applications": (482, 226)}
