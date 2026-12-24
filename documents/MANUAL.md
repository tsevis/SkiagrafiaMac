# Skiagrafia for macOS: User Manual

*Version 0.1.3*

Skiagrafia finds the objects you name in a photograph, cuts a mask for each
one, and exports them as SVG and TIFF layers. Everything runs on your Mac.

This manual covers the native Mac app. The Python application has
[its own manual](https://github.com/tsevis/skiagrafia/blob/main/docs/MANUAL.md).

## Contents

1. [Before you start](#1-before-you-start)
2. [The window](#2-the-window)
3. [One image](#3-one-image)
4. [A folder of images](#4-a-folder-of-images)
5. [Stopping, quitting and resuming](#5-stopping-quitting-and-resuming)
6. [Processing options](#6-processing-options)
7. [Where the files go](#7-where-the-files-go)
8. [Settings](#8-settings)
9. [Keyboard shortcuts](#9-keyboard-shortcuts)
10. [When something goes wrong](#10-when-something-goes-wrong)

## 1. Before you start

The app needs the Python core and its models, which are installed separately.
Follow [Installing a release build](../README.md#installing-a-release-build)
once. If the app lives in `/Applications`, tell it where the core is:

```bash
defaults write local.tsevis.skiagrafia legacySourcePath ~/skiagrafia
```

At launch the app checks the local engine. **Process** and **Start Batch**
stay disabled until the check reports **Ready**. If it reports that something
needs attention, the list names what is missing. Fix it and press **Check
Local Engine**.

## 2. The window

The control fixed at the top of the left column switches between **Single Image**
and **Batch**. The left column holds the steps of a run in order, the middle
shows your images, and the right column shows the results. The bar at the
bottom says what the app is doing.

## 3. One image

1. **Open an image.** Use **Open Image…** or drop a file on the canvas. PNG,
   JPEG, TIFF, BMP and WebP are supported.
2. **Scan** (optional). A local vision model suggests objects, listed on the
   right. Press **Confirm** on the ones you want. A suggestion is never used
   until you confirm it.
3. **Add labels yourself**, if you prefer, under *Confirmed labels*: one
   object per label, such as `monitor`.
4. **Write a selection request** (optional), such as "only the leftmost red
   bag; exclude captions". It guides the scan and never creates a mask.
5. **Draw a box** (optional) when an object is missed: choose a label under
   *Draw Manual Box*, then drag on the image.
6. **Process Confirmed Labels.**

The canvas shows **Original**, **Composite** or **Masks**. Pinch or use the
magnifier buttons to zoom, drag to move, and press **Fit** to reset. The eye
beside each layer on the right hides or shows its mask. Hiding a layer does
not change the exported files.

Anything the run could not do is listed under *What this run could not do*.

### Domain Guides and presets

If a file named `skiagrafia_guide.toml` sits beside the image, the app uses it
and says so. Choosing a **Preset** replaces it with a vocabulary the core
ships, and fills in the selection request, which you can still edit.

## 4. A folder of images

1. **Choose Folder…** The app finds the supported images, including those in
   subfolders.
2. **Review them.** Each card has an **Included / Skipped** button.
3. **Add the labels** for the whole batch. At least one is required.
   **Use a saved template** fills them in from the Python application, and
   lists any setting it could not apply.
4. **Adjust single images** with the *Triage* menu on a card. Skip a label for
   that image only, or keep just one instance of it: the leftmost, rightmost,
   largest or smallest.
5. **Start Local Batch.**

Images are processed one at a time. If one fails, the rest continue. The
number of images per minute and the time remaining appear after the first
image finishes. While a batch runs, the folder and its settings are locked.

When it ends:

- **Retry Failed Images** runs only the failed ones again.
- **Validate Existing Outputs** checks that the recorded files still exist,
  and processes again any image whose files are gone.
- **Show real outputs**, beside a finished image, opens its folder.

## 5. Stopping, quitting and resuming

**Cancel** stops at the next safe point. If the engine does not answer within
a few seconds, the app ends it.

You can quit during a batch. Finished images are kept, and the image in
progress goes back to waiting. To continue, reopen the batch from *Recent
local batches* or with **Open Existing Batch…**, then press **Resume
Unfinished Images**.

Keep the batch folder where it is until the batch is finished. A batch that
has been moved cannot be resumed.

A single image that is interrupted has to be processed again.

## 6. Processing options

Anything left on **From preferences** follows the Python application's
settings, which this app never edits.

| Option | What it does |
|---|---|
| **Output** | SVG and TIFF, SVG only, or TIFF only. |
| **Output quality** | Fast: binary alpha. Balanced: object matte. Detailed: full-resolution edges. |
| **Semantic effort** | How hard the vision model works before it answers. |
| **Discover child parts** | Also looks for parts of each object, such as the leaves of a plant. |
| **Preserve fine paths** | Keeps small detail in the vector paths. |
| **Solid masks** | Fills small holes and closes narrow notches. Leave it off for lettering, wire, and anything with real holes. |
| **Verify objects** | Asks the vision model about each object and drops icons or pictures of it. Adds about a second per object. |
| **Refine edges** | Redraws each outline with BiRefNet for a closer edge. Slower, and needs BiRefNet in the model library. |

## 7. Where the files go

Unless you choose a folder under *Destination*, results go to
`~/Library/Application Support/Skiagrafia`. Single images are written to an
`Exports` folder inside the destination, and batches to a `Batch` folder. Each
run gets its own folder. Your original images are never changed.

## 8. Settings

Open them with ⌘, .

- **Model library**: the folder that holds the models, if it is not the
  core's default.
- **Development segmentation backend**: Automatic, SAM 2.1 or MLX SAM 3.
- **Semantic VLM backend**: Automatic, Ollama, llama.cpp or Managed local.
  With *Managed local* the core starts its own `llama-server` when it needs it
  and stops it afterwards.
- **Results**: the same destination folder shown in the left column.

*Automatic* means whatever the Python application has saved. The remaining
fields are overrides for testing.

## 9. Keyboard shortcuts

| Shortcut | Action |
|---|---|
| ⌘O | Open Image |
| ⇧⌘O | Choose Batch Folder |
| ⌘1 / ⌘2 | Single Image / Batch |
| ⌘R | Scan Image |
| ⌘P | Process Confirmed Labels |
| ⌘. | Cancel the current image |
| ⇧⌘. | Cancel the batch |

## 10. When something goes wrong

- **Process or Start is disabled.** Check that the engine reports *Ready*,
  that there is at least one confirmed label, and that no box is being drawn.
- **"Could not find the local sibling Python checkout".** The app does not
  know where the core is. See [Before you start](#1-before-you-start).
- **The scan finds nothing.** Add the label yourself, or draw a box.
- **The scan fails with Ollama or llama.cpp.** The startup check does not
  contact these services. Make sure yours is running.
- **"The results folder is no longer there".** Choose another destination.
