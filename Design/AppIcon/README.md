# App icon source

## Current icon: marionette

The app ships `MacPuppet/AppIcon.icon` (Icon Composer format), which comes from
the A1 draft in `drafts/build.py`. To change it, edit `marionette()` there, then
from this folder:

    ./drafts/build.py                                   # all drafts, into drafts/out (not committed)
    cp -R drafts/out/A1-marionette.icon/. ../../MacPuppet/AppIcon.icon/

The script needs Python with Pillow, and Xcode for Icon Composer's renderer.
`drafts/out/overview.png` compares every draft in every home screen style.
