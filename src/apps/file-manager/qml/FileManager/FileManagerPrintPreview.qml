pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Shapes
import Vibranium.Common.Ui 1.0

// A schematic page, not a document renderer. The caller chooses one of six
// precomposed skeletons (text / PDF / image, portrait / landscape) and the
// paper ratio from the selected media; this item only fits that paper into the
// available space and paints the matching shapes.
//
// The text skeleton is a structured document rather than a stack of equal
// bars: a title and subtitle, section headings, paragraphs whose lines are
// built from individual word shapes with varying lengths, gaps and fills, a
// bulleted list, a tinted callout and a closing rule. The page therefore
// reads as a live document at a glance while staying a few dozen rectangles.
//
// `monochrome` selects the palette. The color palette paints headings and
// illustrations from the theme's accents; the monochrome palette collapses
// them onto the same ink the body uses, so selecting Color or Monochrome in
// the print configuration repaints the preview from the same reactive value.
//
// `scaling` is the IPP print-scaling choice. The sheet keeps its paper size and
// the document inside it grows or shrinks as a share of the sheet, which is
// enough to read what the mode does: Fit insets the document, Fill lets it
// cover the sheet and crop at the edges, Actual size keeps the 1:1 layout.
// The sizes are schematic on purpose; this is not a page descriptor.
Item {
  id: root

  objectName: "fileManagerPrintPreview"

  property string kind: "text"
  property bool landscape: false
  property bool monochrome: false
  // Width divided by height, portrait. The selected orientation flips it.
  property real portraitAspect: 210 / 297
  // IPP print-scaling id; empty means the queue does not offer the option, so
  // the sheet stays at its natural coverage.
  property string scaling: ""
  readonly property real documentScale: {
    const mode = String(root.scaling).toLowerCase()
    if (mode === "fill") return 1.18
    if (mode === "fit" || mode === "auto-fit") return 0.86
    // Automatic decides per page; a slight inset reads as "it may scale".
    if (mode === "auto") return 0.93
    return 1
  }

  readonly property real paperAspect: {
    const ratio = Math.max(0.01, root.portraitAspect)
    return root.landscape ? 1 / ratio : ratio
  }
  // The pane already carries its own inset; the sheet takes everything else
  // minus a hairline, so a portrait page reads as a page rather than a card
  // floating in an empty frame. The height term keeps the ratio exact when
  // the pane is wider than the rotated sheet.
  readonly property real paperWidth: Math.min(Math.max(0, root.width - 12),
    Math.max(0, root.height - 12) * root.paperAspect)
  readonly property real paperHeight: root.paperAspect > 0
    ? root.paperWidth / root.paperAspect : 0

  // ---------------------------------------------------------------- palette
  // One owner for every ink on the page. The monochrome branch reuses the
  // body ink so the gray sheet has no stray accent, and the color branch
  // paints headings and illustrations from the theme.
  readonly property color ink: Ui.solid("background_2")
  readonly property color paperColor: Ui.solid("foreground_0")
  readonly property color accentInk: root.monochrome ? root.ink : Ui.solid("accent")
  readonly property color headingInk: root.monochrome ? root.ink : root.accentInk
  readonly property color blockInk: root.monochrome
    ? Ui.tint("background_0", 0.30) : Ui.tint("blue", 0.24)
  // Monochrome is a gray sheet, not transparent washes: tint is an alpha
  // of the palette leaf, so foreground-0 tints on paper would be paper. The
  // mono branch therefore mixes two opaque leaves into gray ink.
  readonly property color illustrationSky: root.monochrome
    ? Ui.mix("foreground_0", "background_2", 0.10) : Ui.tint("blue", 0.30)
  readonly property color illustrationSun: root.monochrome
    ? Ui.mix("foreground_0", "background_2", 0.55) : Ui.tint("yellow", 0.8)
  readonly property color illustrationFar: root.monochrome
    ? Ui.mix("foreground_0", "background_2", 0.40) : Ui.tint("green", 0.55)
  readonly property color illustrationNear: root.monochrome
    ? Ui.mix("foreground_0", "background_2", 0.26) : Ui.tint("green", 0.34)
  // A document reads as live when it carries some variation: a highlighted
  // link word and a tinted callout do that without becoming decoration.
  readonly property color linkInk: root.monochrome
    ? root.ink : Ui.solid("blue")
  readonly property color calloutInk: root.monochrome
    ? Ui.mix("foreground_0", "background_2", 0.12) : Ui.tint("blue", 0.14)

  // The text skeleton's structure, published at the page level so a probe can
  // assert what the document represents without walking the delegates.
  readonly property alias textBlocks: content.textBlocks
  readonly property alias pdfBlocks: content.pdfBlocks
  readonly property alias textLineCount: content.textLineCount
  readonly property alias textWordCount: content.textWordCount
  readonly property alias textParagraphCount: content.textParagraphCount
  readonly property alias documentTitle: content.documentTitle

  // Global rounding, clamped to what a bar of this height can carry: a 2px
  // line with a 16px radius would become a pill, not a rounded line.
  function blockRadius(height) {
    return Math.max(0, Math.min(RoundingPolicy.radius, height / 2))
  }

  Rectangle {
    width: paper.width
    height: paper.height
    anchors.centerIn: paper
    anchors.horizontalCenterOffset: 2
    anchors.verticalCenterOffset: 4
    radius: paper.radius
    color: "#42000000"
    opacity: 0.65
  }

  Rectangle {
    id: paper

    objectName: "fileManagerPrintPaper"
    anchors.centerIn: parent
    width: root.paperWidth
    height: root.paperHeight
    radius: Math.max(1, Math.min(root.blockRadius(Math.min(width, height)),
      Math.min(width, height) * 0.02))
    color: root.paperColor
    border.width: 1
    border.color: Ui.tint("background_0", 0.22)
    // Fill page scales the document past the sheet; the paper edge is the
    // crop.
    clip: true
  }

  Item {
    id: content

    anchors.fill: paper
    anchors.margins: Math.max(6, Math.min(paper.width, paper.height) * 0.09)
    clip: true
    // One transform for every skeleton: text, PDF and image all live inside
    // this item, so the scaling choice reads the same on each of them.
    scale: root.documentScale
    transformOrigin: Item.Center

    // --------------------------------------------------------------- text
    // A page of text: title, subtitle, section headings, paragraphs, a short
    // list, a callout and a closing rule. All rhythm is a share of the page,
    // so the document keeps its proportions with any paper ratio. A line
    // block is one pitch tall while its bar is only bodyHeight, which is
    // what leaves a line gap; a gap block adds paragraph spacing.
    readonly property real bodyHeight: Math.max(1.6,
      content.height * (root.landscape ? 0.014 : 0.016))
    readonly property real linePitch: content.bodyHeight * 1.85
    readonly property real blockGap: content.bodyHeight * 1.1
    readonly property real wordGap: Math.max(1, content.bodyHeight * 0.55)

    // Deterministic word lengths.
    readonly property var wordUnits: [7, 4, 9, 3, 6, 2, 8, 5]

    function wordFractions(seed, count) {
      const values = []
      let sum = 0
      for (let w = 0; w < count; w++) {
        const unit = content.wordUnits[(seed * 3 + w) % content.wordUnits.length]
        values.push(unit)
        sum += unit
      }
      for (let w = 0; w < values.length; w++) values[w] = values[w] / sum
      return values
    }

    function line(fill, seed, linkIndex) {
      return { kind: "line", fill: fill,
        words: content.wordFractions(seed, 2 + (seed % 3)),
        link: linkIndex ?? -1 }
    }

    function listItem(fill, seed) {
      return { kind: "list", fill: fill,
        words: content.wordFractions(seed + 4, 2 + (seed % 2)),
        link: -1 }
    }

    function paragraph(seed, count, linkLine) {
      const out = []
      for (let i = 0; i < count; i++) {
        const last = i === count - 1
        out.push(content.line(last ? 0.3 + ((seed + i) % 4) * 0.07
          : 0.92 + ((seed + i) % 3) * 0.03, seed + i,
          i === linkLine ? 1 : -1))
      }
      return out
    }

    function buildTextBlocks() {
      const blocks = []
      const portrait = !root.landscape
      blocks.push({ kind: "title", fill: portrait ? 0.52 : 0.4 })
      blocks.push({ kind: "gap", units: 0.9 })
      blocks.push({ kind: "subtitle", fill: portrait ? 0.26 : 0.19 })
      blocks.push({ kind: "gap", units: 1.0 })
      blocks.push({ kind: "heading", fill: 0.3 })
      const first = content.paragraph(1, portrait ? 4 : 3, 2)
      for (let i = 0; i < first.length; i++) blocks.push(first[i])
      blocks.push({ kind: "gap", units: 1.15 })
      const second = content.paragraph(5, portrait ? 5 : 3, -1)
      for (let i = 0; i < second.length; i++) blocks.push(second[i])
      blocks.push({ kind: "gap", units: 1.15 })
      blocks.push({ kind: "heading", fill: 0.24 })
      blocks.push(content.line(0.6, 3, -1))
      blocks.push(content.listItem(0.62, 2))
      blocks.push(content.listItem(0.7, 3))
      blocks.push(content.listItem(0.5, 4))
      blocks.push({ kind: "gap", units: 1.15 })
      blocks.push({ kind: "callout" })
      blocks.push({ kind: "gap", units: 1.7 })
      const third = content.paragraph(9, portrait ? 3 : 2, -1)
      for (let i = 0; i < third.length; i++) blocks.push(third[i])
      blocks.push({ kind: "gap", units: 1.15 })
      const fourth = content.paragraph(14, portrait ? 3 : 2, -1)
      for (let i = 0; i < fourth.length; i++) blocks.push(fourth[i])
      blocks.push({ kind: "gap", units: 1.3 })
      blocks.push({ kind: "rule" })
      blocks.push({ kind: "gap", units: 0.7 })
      blocks.push(content.line(0.3, 12, -1))
      return blocks
    }

    readonly property var textBlocks: content.buildTextBlocks()

    // The PDF page keeps the same block engine but tells a different story:
    // a title with a metadata row, a section, an embedded figure with a
    // caption, then a second section and a closing rule. It is a document
    // with a figure, not the text sheet with a rectangle dropped in.
    function buildPdfBlocks() {
      const blocks = []
      const portrait = !root.landscape
      blocks.push({ kind: "title", fill: portrait ? 0.5 : 0.4 })
      blocks.push({ kind: "gap", units: 0.5 })
      blocks.push({ kind: "meta" })
      blocks.push({ kind: "gap", units: 1.0 })
      blocks.push({ kind: "heading", fill: 0.28 })
      const intro = content.paragraph(0, 3, -1)
      for (let i = 0; i < intro.length; i++) blocks.push(intro[i])
      blocks.push({ kind: "gap", units: 1.2 })
      blocks.push({ kind: "figure" })
      blocks.push({ kind: "gap", units: 0.7 })
      blocks.push(content.line(0.45, 7, -1))
      blocks.push({ kind: "gap", units: 1.2 })
      blocks.push({ kind: "heading", fill: 0.22 })
      const body = content.paragraph(2, 4, -1)
      for (let i = 0; i < body.length; i++) blocks.push(body[i])
      blocks.push({ kind: "gap", units: 1.2 })
      const tail = content.paragraph(8, 3, -1)
      for (let i = 0; i < tail.length; i++) blocks.push(tail[i])
      blocks.push({ kind: "gap", units: 1.2 })
      const closing = content.paragraph(13, 2, -1)
      for (let i = 0; i < closing.length; i++) blocks.push(closing[i])
      blocks.push({ kind: "gap", units: 1.3 })
      blocks.push({ kind: "rule" })
      blocks.push({ kind: "gap", units: 0.7 })
      blocks.push(content.line(0.26, 11, -1))
      return blocks
    }

    readonly property var pdfBlocks: content.buildPdfBlocks()

    // Probe and test hooks: the document's structure is part of what the
    // skeleton promises, so it is readable without walking the delegates.
    readonly property int textLineCount: {
      let count = 0
      for (const block of content.textBlocks)
        if (block.kind === "line") count++
      return count
    }
    readonly property int textWordCount: {
      let count = 0
      for (const block of content.textBlocks)
        if (block.kind === "line" || block.kind === "list") count += block.words.length
      return count
    }
    readonly property int textParagraphCount: {
      let count = 0
      let running = false
      for (const block of content.textBlocks) {
        if (block.kind === "line") {
          if (!running) count++
          running = true
        } else {
          running = false
        }
      }
      return count
    }
    readonly property bool documentTitle: root.kind === "text"
      && content.textBlocks.length > 0

    Column {
      id: textPage

      visible: root.kind === "text" || root.kind === "pdf"
      width: content.width
      spacing: 0

      Repeater {
        model: root.kind === "pdf" ? content.pdfBlocks : content.textBlocks

        delegate: Item {
          id: textBlock

          required property var modelData
          required property int index

          readonly property string blockKind: String(textBlock.modelData.kind ?? "line")
          readonly property var words: textBlock.modelData.words ?? []
          readonly property real barHeight: {
            if (textBlock.blockKind === "title") return content.bodyHeight * 2.2
            if (textBlock.blockKind === "heading") return content.bodyHeight * 1.5
            if (textBlock.blockKind === "subtitle") return content.bodyHeight * 1.1
            return content.bodyHeight
          }
          readonly property real inset: textBlock.blockKind === "list"
            ? content.bodyHeight * 1.6 : 0
          readonly property real lineWidth: Math.max(1, textPage.width
            * Number(textBlock.modelData.fill ?? 0.9) - textBlock.inset)
          readonly property real wordWidth: Math.max(1, textBlock.lineWidth
            - Math.max(0, textBlock.words.length - 1) * content.wordGap)

          width: textPage.width
          height: {
            if (textBlock.blockKind === "gap")
              return content.blockGap * Number(textBlock.modelData.units ?? 1)
            if (textBlock.blockKind === "callout") return content.bodyHeight * 6.5
            if (textBlock.blockKind === "figure") return content.bodyHeight * 12
            if (textBlock.blockKind === "meta") return content.bodyHeight * 1.2
            if (textBlock.blockKind === "rule") return Math.max(1, content.bodyHeight * 0.16)
            if (textBlock.blockKind === "line" || textBlock.blockKind === "list")
              return content.linePitch
            return textBlock.barHeight
          }

          // Title, section heading and subtitle bars.
          Rectangle {
            visible: textBlock.blockKind === "title" || textBlock.blockKind === "heading"
              || textBlock.blockKind === "subtitle"
            width: textPage.width * Number(textBlock.modelData.fill ?? 0.4)
            height: textBlock.barHeight
            radius: root.blockRadius(height)
            color: textBlock.blockKind === "subtitle" ? root.ink : root.headingInk
            opacity: textBlock.blockKind === "title" ? 0.92
              : textBlock.blockKind === "subtitle" ? 0.45 : 0.8
          }

          // A hairline above the page's closing line.
          Rectangle {
            visible: textBlock.blockKind === "rule"
            width: parent.width
            height: Math.max(1, content.bodyHeight * 0.16)
            radius: height / 2
            color: root.ink
            opacity: 0.3
            anchors.verticalCenter: parent.verticalCenter
          }

          // The PDF metadata row: author, date and version as three short
          // bars on one line, the way a generated document's header reads.
          Row {
            visible: textBlock.blockKind === "meta"
            width: parent.width
            spacing: content.wordGap
            anchors.verticalCenter: parent.verticalCenter

            Repeater {
              model: [0.16, 0.1, 0.22]

              delegate: Rectangle {
                required property real modelData

                width: textPage.width * modelData
                height: content.bodyHeight * 0.8
                radius: root.blockRadius(height)
                color: root.ink
                opacity: 0.4
              }
            }
          }

          // The embedded figure: a tinted plate with a small bar chart. The
          // tallest bar takes the accent so the plate reads as an image, not
          // as another paragraph.
          Rectangle {
            visible: textBlock.blockKind === "figure"
            width: parent.width
            height: parent.height
            radius: Math.min(RoundingPolicy.radius, height * 0.06)
            color: root.blockInk
            border.width: 1
            border.color: Ui.tint("background_0", 0.16)

            Row {
              id: figureBars

              anchors.left: parent.left
              anchors.right: parent.right
              anchors.bottom: parent.bottom
              anchors.margins: content.bodyHeight * 1.2
              height: parent.height * 0.62
              spacing: content.bodyHeight * 0.8

              Repeater {
                model: [0.38, 0.64, 0.5, 0.92, 0.72]

                delegate: Rectangle {
                  required property real modelData
                  required property int index

                  width: (figureBars.width - 4 * figureBars.spacing) / 5
                  height: figureBars.height * modelData
                  anchors.bottom: parent.bottom
                  radius: Math.min(RoundingPolicy.radius, width * 0.2)
                  color: index === 3 ? root.headingInk : root.ink
                  opacity: index === 3 ? 0.55 : 0.4
                }
              }
            }
          }

          // One line of body text: a bullet when the block is a list item,
          // then word shapes whose widths sum to the line's fill.
          Row {
            visible: textBlock.blockKind === "line" || textBlock.blockKind === "list"
            width: parent.width
            height: parent.height
            spacing: content.wordGap
            anchors.verticalCenter: parent.verticalCenter

            Rectangle {
              visible: textBlock.blockKind === "list"
              width: Math.max(2, content.bodyHeight * 0.72)
              height: width
              radius: width / 2
              color: root.headingInk
              opacity: 0.8
              anchors.verticalCenter: parent.verticalCenter
            }

            Row {
              width: textBlock.lineWidth
              spacing: content.wordGap
              anchors.verticalCenter: parent.verticalCenter

              Repeater {
                model: textBlock.words

                delegate: Rectangle {
                  required property var modelData
                  required property int index

                  width: Math.max(1, textBlock.wordWidth * Number(modelData))
                  height: content.bodyHeight
                  radius: root.blockRadius(height)
                  color: index === Number(textBlock.modelData.link ?? -1)
                    ? root.linkInk : root.ink
                  opacity: index === Number(textBlock.modelData.link ?? -1)
                    ? 0.85 : 0.7
                }
              }
            }
          }

          // The callout: a tinted box with three short bars, the page's one
          // block of emphasis. Mono uses opaque gray, the color palette a
          // blue wash.
          Rectangle {
            visible: textBlock.blockKind === "callout"
            width: parent.width
            height: parent.height
            radius: Math.min(RoundingPolicy.radius, height * 0.12)
            color: root.calloutInk
            border.width: 1
            border.color: Ui.tint("background_0", 0.12)

            Column {
              x: Math.max(3, content.bodyHeight * 1.4)
              y: Math.max(3, content.bodyHeight * 1.1)
              width: parent.width - Math.max(3, content.bodyHeight * 2.8)
              spacing: content.bodyHeight * 0.65

              Repeater {
                model: [0.66, 0.82, 0.44]

                delegate: Rectangle {
                  required property real modelData

                  width: parent.width * modelData
                  height: content.bodyHeight
                  radius: root.blockRadius(height)
                  color: root.ink
                  opacity: 0.62
                }
              }
            }
          }
        }
      }
    }

    // -------------------------------------------------------------- image
    Rectangle {
      id: photo

      objectName: "fileManagerPrintImagePlaceholder"
      visible: root.kind === "image"
      anchors.fill: parent
      radius: Math.min(RoundingPolicy.radius, Math.min(width, height) * 0.02)
      color: root.illustrationSky
      border.width: 1
      border.color: Ui.tint("background_0", 0.18)
      clip: true

      Rectangle {
        width: photo.width * (root.landscape ? 0.16 : 0.22)
        height: width
        radius: width / 2
        x: photo.width * (root.landscape ? 0.7 : 0.58)
        y: photo.height * 0.16
        color: root.illustrationSun
        opacity: 0.85
      }

      Shape {
        anchors.fill: parent
        preferredRendererType: Shape.CurveRenderer

        ShapePath {
          fillColor: root.illustrationFar
          strokeColor: "transparent"
          startX: 0
          startY: photo.height
          PathLine {
            x: photo.width * 0.33
            y: photo.height * (root.landscape ? 0.42 : 0.56)
          }
          PathLine {
            x: photo.width * 0.62
            y: photo.height
          }
        }

        ShapePath {
          fillColor: root.illustrationNear
          fillRule: ShapePath.WindingFill
          strokeColor: "transparent"
          startX: photo.width * 0.4
          startY: photo.height
          PathLine {
            x: photo.width * 0.7
            y: photo.height * (root.landscape ? 0.5 : 0.64)
          }
          PathLine {
            x: photo.width
            y: photo.height
          }
        }
      }
    }
  }
}
