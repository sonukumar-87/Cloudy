# Cloudy! · One voice. Four windows.

Open [index.html](index.html) on your Mac. This is an illustrated introduction to Cloudy. Playing it never activates a microphone, controls desktop apps or makes a model request. Both the artwork and the fonts load locally.

![The three scenes of Cloudy](cover.webp)

**Play comic** runs the three scenes in order. Tap a panel to play its scene again. Use the pause button to freeze both the animation and the story timer, or press Escape to dismiss the speech bubble. With Reduce Motion on, the comic uses still panels. The LinkedIn button opens [Sonu’s profile](https://www.linkedin.com/in/sonu-k-99a860354/).

## Files

* [index.html](index.html) contains the layout and inline motion paths. [cloudy.css](cloudy.css) contains the panel layout, typography and animation timing. [comic.js](comic.js) controls playback, focus, tab visibility and the celebration.
* [Fredoka](fonts/Fredoka-OFL.txt) and [Knewave](fonts/Knewave-OFL.txt) are bundled with their SIL Open Font Licenses.
* [cover.webp](cover.webp) is an animated preview for GitHub. The site loads the separate images in [assets](assets/) to avoid downloading the preview.

## Check the layout

With Chrome and Node available, run these commands from the repository root. The test uses a fresh headless browser with no sign-in. It checks eight viewport sizes, button targets, the comic timeline, replay, Escape and reduced motion. Screenshots stay under the ignored build folder.

```sh
npm install --prefix .build/site-test --ignore-scripts --no-audit --no-fund playwright-core@1.66.0
node Website/test.cjs
```
