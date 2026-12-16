# Cloudy! · One voice. Four windows.

Open [index.html](index.html) on your Mac. This is an illustrated introduction to Cloudy. Playing it never activates a microphone, controls desktop apps or makes a model request. Both the artwork and the fonts load locally.

![The three scenes of Cloudy](cover.webp)

**Play comic** runs the three scenes in order. Tap a panel to play its scene again. Use the pause button to freeze both the animation and the story timer, or press Escape to dismiss the speech bubble. With Reduce Motion on, the comic uses still panels. The LinkedIn button opens [Sonu’s profile](https://www.linkedin.com/in/sonu-k-99a860354/).

**How it works** stops the comic and jumps to **Cloudy on Mac**. Try the example requests in the Mac app, or open the [Agents screenshot](assets/agents.png) at full size. **Back to comic** returns to the cover. Both links work with the keyboard.

Cloudy runs on Apple silicon with macOS 26 or later. Follow the [Mac setup guide](https://github.com/sonukumar-87/Cloudy#build-on-your-mac) to build the app. In Cloudy, open **Settings → Agents → Work in the background** to give a task to one open window. Up to four windows can work at once, one per app.

## Files

* [index.html](index.html) contains the layout and inline motion paths. [cloudy.css](cloudy.css) contains the panel layout, typography and animation timing. [comic.js](comic.js) controls playback, focus, tab visibility and the celebration.
* [Fredoka](fonts/Fredoka-OFL.txt) and [Knewave](fonts/Knewave-OFL.txt) are bundled with their SIL Open Font Licenses.
* [cover.webp](cover.webp) is an animated preview for GitHub. The site loads the separate images in [assets](assets/) to avoid downloading the preview.
* [agents.png](assets/agents.png) shows the Mac app’s settings. The page leaves out the empty space below the controls. Opening the image shows the complete screenshot.

## Check the layout

With Chrome and Node available, run these commands from the repository root. Skip the first command if Playwright Core is already installed in `.build/site-test`.

```sh
npm install --prefix .build/site-test --ignore-scripts --no-audit --no-fund playwright-core@1.66.0
node Website/test.cjs
```

The test opens the local page in a fresh headless Chrome session. It checks 12 viewport sizes, including landscape phones, and saves screenshots in `.build/WebReview`. It checks image loading, link destinations, keyboard navigation, comic playback, pause, replay, Escape, panel taps and reduced motion. External links are checked without visiting them.
