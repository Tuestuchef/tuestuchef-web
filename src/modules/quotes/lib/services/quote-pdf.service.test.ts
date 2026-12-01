import sharp from "sharp"
import { describe, expect, it, vi } from "vitest"

vi.mock("@/common/lib/db/supabase-server.client", () => ({
  createSupabaseServerClient: async () => ({}),
}))

import { prepareGalleryImage } from "./quote-pdf.service"

describe("prepareGalleryImage", () => {
  it("convierte WEBP a JPG reducido con sharp y devuelve un Buffer estándar", async () => {
    const webp = await sharp({ create: { width: 1600, height: 1200, channels: 3, background: { r: 150, g: 13, b: 19 } } }).webp().toBuffer()
    const result = await prepareGalleryImage(webp, sharp, "products/p/test.webp")
    expect(result).not.toBeNull()
    expect(result?.format).toBe("jpg")
    expect(result?.data.subarray(0, 3)).toEqual(Buffer.from([0xff, 0xd8, 0xff]))
    expect(result?.data.buffer instanceof SharedArrayBuffer).toBe(false)
  })

  it("respalda con el JPG o PNG original si sharp no está disponible o falla", async () => {
    const jpg = await sharp({ create: { width: 120, height: 120, channels: 3, background: { r: 15, g: 15, b: 15 } } }).jpeg().toBuffer()
    const png = await sharp({ create: { width: 120, height: 120, channels: 4, background: { r: 150, g: 13, b: 19, alpha: 1 } } }).png().toBuffer()
    const webp = await sharp({ create: { width: 120, height: 120, channels: 3, background: { r: 15, g: 15, b: 15 } } }).webp().toBuffer()

    expect(await prepareGalleryImage(jpg, null)).toEqual({ data: jpg, format: "jpg" })
    expect(await prepareGalleryImage(png, null)).toEqual({ data: png, format: "png" })
    expect(await prepareGalleryImage(webp, null)).toBeNull()

    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})
    const brokenSharp = (() => {
      throw new Error("libvips missing")
    }) as unknown as typeof sharp
    expect(await prepareGalleryImage(jpg, brokenSharp, "quotes/images/test.jpg")).toEqual({ data: jpg, format: "jpg" })
    expect(await prepareGalleryImage(webp, brokenSharp, "quotes/images/test.webp")).toBeNull()
    expect(errorSpy).toHaveBeenCalled()
    errorSpy.mockRestore()
  })

  it("copia buffers respaldados por SharedArrayBuffer a un ArrayBuffer normal", async () => {
    const jpg = await sharp({ create: { width: 40, height: 40, channels: 3, background: { r: 200, g: 0, b: 0 } } }).jpeg().toBuffer()
    const shared = new SharedArrayBuffer(jpg.length)
    const sharedView = Buffer.from(shared)
    jpg.copy(sharedView)

    const fakeSharp = (() => ({
      rotate: () => fakeSharp(),
      resize: () => fakeSharp(),
      flatten: () => fakeSharp(),
      jpeg: () => fakeSharp(),
      toBuffer: async () => sharedView,
    })) as unknown as typeof sharp

    const result = await prepareGalleryImage(jpg, fakeSharp, "quotes/images/shared.jpg")
    expect(result).not.toBeNull()
    expect(result?.format).toBe("jpg")
    expect(result?.data.buffer instanceof SharedArrayBuffer).toBe(false)
    expect(result?.data).toEqual(jpg)
  })
})
