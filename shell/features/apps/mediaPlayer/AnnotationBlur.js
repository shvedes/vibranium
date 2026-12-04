.pragma library

// Blur the already painted pixels within a document-space rectangle. The
// preview uses a scaled backing and export can rotate by a quarter turn.
function paint(ctx, rect, cw, ch, sx, sy, angle) {
  const x = rect.x
  const y = rect.y
  let left = x
  let top = y
  let width = rect.w
  let height = rect.h
  let canvasWidth = cw
  let canvasHeight = ch
  if (angle === 90) {
    left = ch - y - rect.h
    top = x
  } else if (angle === 180) {
    left = cw - x - rect.w
    top = ch - y - rect.h
  } else if (angle === 270) {
    left = y
    top = cw - x - rect.w
  }
  if (angle % 180 !== 0) {
    width = rect.h
    height = rect.w
    canvasWidth = ch
    canvasHeight = cw
  }
  const x0 = Math.max(0, Math.floor(left * sx))
  const y0 = Math.max(0, Math.floor(top * sy))
  const maxX = Math.round(canvasWidth * sx)
  const maxY = Math.round(canvasHeight * sy)
  const x1 = Math.min(maxX, Math.ceil((left + width) * sx))
  const y1 = Math.min(maxY, Math.ceil((top + height) * sy))
  if (x1 <= x0 || y1 <= y0) return

  const radius = Math.max(2, Math.round(32 * Math.max(1, Math.max(cw, ch) / 2048) * Math.min(sx, sy)))
  const readX = Math.max(0, x0 - radius)
  const readY = Math.max(0, y0 - radius)
  const readW = Math.min(maxX, x1 + radius) - readX
  const readH = Math.min(maxY, y1 + radius) - readY
  // Qt's Canvas pixel array is a native wrapper with expensive indexed
  // access. Resample in Qt before handing bounded work to JavaScript.
  const scale = Math.min(1, 96 / Math.max(readW, readH))
  const sampleW = Math.max(1, Math.round(readW * scale))
  const sampleH = Math.max(1, Math.round(readH * scale))
  const source = ctx.getImageData(readX, readY, readW, readH)

  ctx.save()
  ctx.setTransform(1, 0, 0, 1, 0, 0)
  let input = source
  if (scale < 1) {
    ctx.clearRect(readX, readY, sampleW, sampleH)
    ctx.drawImage(source, readX, readY, sampleW, sampleH)
    input = ctx.getImageData(readX, readY, sampleW, sampleH)
    ctx.putImageData(source, readX, readY, 0, 0, sampleW, sampleH)
  }
  const result = ctx.createImageData(sampleW, sampleH)
  filter(input.data, result.data, sampleW, sampleH, Math.max(1, Math.round(radius * scale)))
  ctx.beginPath()
  ctx.rect(x0, y0, x1 - x0, y1 - y0)
  ctx.clip()
  ctx.clearRect(x0, y0, x1 - x0, y1 - y0)
  ctx.drawImage(result, readX, readY, readW, readH)
  ctx.restore()
}

function filter(input, output, width, height, radius) {
  const span = 2 * radius + 1
  const horizontal = new Uint8Array(width * height * 4)
  // Average premultiplied channels so partially transparent images and inks
  // retain color at the edges of the blur. Read each native wrapper index once.
  const pixels = new Uint8Array(horizontal.length)
  for (let i = 0; i < pixels.length; i += 4) {
    const alpha = input[i + 3]
    pixels[i] = Math.round(input[i] * alpha / 255)
    pixels[i + 1] = Math.round(input[i + 1] * alpha / 255)
    pixels[i + 2] = Math.round(input[i + 2] * alpha / 255)
    pixels[i + 3] = alpha
  }
  for (let y = 0; y < height; y++) {
    for (let channel = 0; channel < 4; channel++) {
      let sum = 0
      for (let k = -radius; k <= radius; k++)
        sum += pixel(pixels, y, k, width, channel)
      for (let x = 0; x < width; x++) {
        horizontal[(y * width + x) * 4 + channel] = Math.round(sum / span)
        sum += pixel(pixels, y, x + radius + 1, width, channel)
          - pixel(pixels, y, x - radius, width, channel)
      }
    }
  }

  for (let x = 0; x < width; x++) {
    const sums = [0, 0, 0, 0]
    for (let k = -radius; k <= radius; k++) {
      const row = Math.max(0, Math.min(height - 1, k))
      for (let channel = 0; channel < 4; channel++)
        sums[channel] += horizontal[(row * width + x) * 4 + channel]
    }
    for (let y = 0; y < height; y++) {
      const i = (y * width + x) * 4
      for (let channel = 0; channel < 3; channel++)
        output[i + channel] = sums[3] > 0 ? Math.min(255, Math.round(sums[channel] * 255 / sums[3])) : 0
      output[i + 3] = Math.round(sums[3] / span)
      const add = Math.min(height - 1, y + radius + 1)
      const remove = Math.max(0, y - radius)
      for (let channel = 0; channel < 4; channel++)
        sums[channel] += horizontal[(add * width + x) * 4 + channel]
          - horizontal[(remove * width + x) * 4 + channel]
    }
  }
}

function pixel(input, row, column, width, channel) {
  const i = (row * width + Math.max(0, Math.min(width - 1, column))) * 4
  return input[i + channel]
}
