import Foundation

/// A photo's placeholder: about 25 bytes that decode to a blurred picture of the right shape. A
/// port of Evan Wallace's ThumbHash reference implementation (public domain,
/// https://github.com/evanw/thumbhash), so hashes are interchangeable with any other port.
public enum ThumbHash {
    /// The longest side `encode` accepts. A larger picture makes the same hash, slowly.
    public static let maxSide = 100

    /// The hash of `width` x `height` pixels of unpremultiplied RGBA, 4 bytes each, rows top to
    /// bottom. Empty when the size is not 1...100 on both sides or `rgba` is too short.
    public static func encode(rgba: [UInt8], width: Int, height: Int) -> Data {
        let w = width, h = height
        guard w >= 1, h >= 1, w <= maxSide, h <= maxSide, rgba.count >= w * h * 4 else { return Data() }
        let count = w * h

        // The average colour, weighted by alpha.
        var avgR = 0.0, avgG = 0.0, avgB = 0.0, avgA = 0.0
        for i in 0..<count {
            let j = i * 4
            let alpha = Double(rgba[j + 3]) / 255
            avgR += alpha / 255 * Double(rgba[j])
            avgG += alpha / 255 * Double(rgba[j + 1])
            avgB += alpha / 255 * Double(rgba[j + 2])
            avgA += alpha
        }
        if avgA > 0 {
            avgR /= avgA
            avgG /= avgA
            avgB /= avgA
        }

        let hasAlpha = avgA < Double(count)
        let lLimit = hasAlpha ? 5.0 : 7.0   // fewer luminance terms when there is alpha
        let longest = Double(max(w, h))
        let lx = max(1, Int(jsRound(lLimit * Double(w) / longest)))
        let ly = max(1, Int(jsRound(lLimit * Double(h) / longest)))
        var l = [Double](repeating: 0, count: count)   // luminance
        var p = [Double](repeating: 0, count: count)   // yellow - blue
        var q = [Double](repeating: 0, count: count)   // red - green
        var a = [Double](repeating: 0, count: count)   // alpha

        // RGBA to LPQA, composited over the average colour.
        for i in 0..<count {
            let j = i * 4
            let alpha = Double(rgba[j + 3]) / 255
            let r = avgR * (1 - alpha) + alpha / 255 * Double(rgba[j])
            let g = avgG * (1 - alpha) + alpha / 255 * Double(rgba[j + 1])
            let b = avgB * (1 - alpha) + alpha / 255 * Double(rgba[j + 2])
            l[i] = (r + g + b) / 3
            p[i] = (r + g) / 2 - b
            q[i] = r - g
            a[i] = alpha
        }

        // A DCT of one channel: the constant term, the varying terms scaled into 0...1, the scale.
        func encodeChannel(_ channel: [Double], _ nx: Int, _ ny: Int) -> (dc: Double, ac: [Double], scale: Double) {
            var dc = 0.0, ac: [Double] = [], scale = 0.0
            var fx = [Double](repeating: 0, count: w)
            for cy in 0..<ny {
                var cx = 0
                while cx * ny < nx * (ny - cy) {
                    var f = 0.0
                    for x in 0..<w {
                        fx[x] = cos(Double.pi / Double(w) * Double(cx) * (Double(x) + 0.5))
                    }
                    for y in 0..<h {
                        let fy = cos(Double.pi / Double(h) * Double(cy) * (Double(y) + 0.5))
                        for x in 0..<w {
                            f += channel[x + y * w] * fx[x] * fy
                        }
                    }
                    f /= Double(count)
                    if cx > 0 || cy > 0 {
                        ac.append(f)
                        scale = max(scale, abs(f))
                    } else {
                        dc = f
                    }
                    cx += 1
                }
            }
            if scale > 0 {
                for i in ac.indices { ac[i] = 0.5 + 0.5 / scale * ac[i] }
            }
            return (dc, ac, scale)
        }
        let lc = encodeChannel(l, max(3, lx), max(3, ly))
        let pc = encodeChannel(p, 3, 3)
        let qc = encodeChannel(q, 3, 3)
        let ac = hasAlpha ? encodeChannel(a, 5, 5) : (dc: 0, ac: [], scale: 0)

        // The constants.
        let isLandscape = w > h
        let header24 = Int(jsRound(63 * lc.dc))
            | Int(jsRound(31.5 + 31.5 * pc.dc)) << 6
            | Int(jsRound(31.5 + 31.5 * qc.dc)) << 12
            | Int(jsRound(31 * lc.scale)) << 18
            | (hasAlpha ? 1 : 0) << 23
        let header16 = (isLandscape ? ly : lx)
            | Int(jsRound(63 * pc.scale)) << 3
            | Int(jsRound(63 * qc.scale)) << 9
            | (isLandscape ? 1 : 0) << 15
        let acStart = hasAlpha ? 6 : 5
        let factors = lc.ac + pc.ac + qc.ac + ac.ac
        var hash = [UInt8](repeating: 0, count: acStart + (factors.count + 1) / 2)
        hash[0] = UInt8(header24 & 255)
        hash[1] = UInt8((header24 >> 8) & 255)
        hash[2] = UInt8((header24 >> 16) & 255)
        hash[3] = UInt8(header16 & 255)
        hash[4] = UInt8((header16 >> 8) & 255)
        if hasAlpha {
            hash[5] = UInt8(Int(jsRound(15 * ac.dc)) | Int(jsRound(15 * ac.scale)) << 4)
        }

        // The varying terms, four bits each.
        for (index, f) in factors.enumerated() {
            hash[acStart + (index >> 1)] |= UInt8(Int(jsRound(15 * f)) << ((index & 1) << 2))
        }
        return Data(hash)
    }

    /// The blurred picture a hash stands for: at most 32 pixels on its longest side, unpremultiplied
    /// RGBA, rows top to bottom. nil when `hash` is not a whole ThumbHash (too short, or not the
    /// length its own header calls for).
    public static func decode(_ hash: Data) -> (width: Int, height: Int, rgba: [UInt8])? {
        let hash = [UInt8](hash)
        guard hash.count >= 5 else { return nil }

        // The constants.
        let header24 = Int(hash[0]) | Int(hash[1]) << 8 | Int(hash[2]) << 16
        let header16 = Int(hash[3]) | Int(hash[4]) << 8
        let lDC = Double(header24 & 63) / 63
        let pDC = Double((header24 >> 6) & 63) / 31.5 - 1
        let qDC = Double((header24 >> 12) & 63) / 31.5 - 1
        let lScale = Double((header24 >> 18) & 31) / 31
        let hasAlpha = header24 >> 23 != 0
        let pScale = Double((header16 >> 3) & 63) / 63
        let qScale = Double((header16 >> 9) & 63) / 63
        let isLandscape = header16 >> 15 != 0
        let limit = hasAlpha ? 5 : 7
        // The shorter side's term count, 1...7 in a real hash (0 would mean no shape at all).
        let stored = header16 & 7
        guard stored >= 1, stored <= limit else { return nil }
        let lx = max(3, isLandscape ? limit : stored)
        let ly = max(3, isLandscape ? stored : limit)

        let acStart = hasAlpha ? 6 : 5
        func termCount(_ nx: Int, _ ny: Int) -> Int {
            var n = 0
            for cy in 0..<ny {
                var cx = cy > 0 ? 0 : 1
                while cx * ny < nx * (ny - cy) {
                    n += 1
                    cx += 1
                }
            }
            return n
        }
        let nibbles = termCount(lx, ly) + 2 * termCount(3, 3) + (hasAlpha ? termCount(5, 5) : 0)
        guard hash.count == acStart + (nibbles + 1) / 2 else { return nil }
        let aDC = hasAlpha ? Double(hash[5] & 15) / 15 : 1
        let aScale = hasAlpha ? Double(hash[5] >> 4) / 15 : 0

        // The varying terms (colour boosted 1.25x to make up for the coarse steps).
        var acIndex = 0
        func decodeChannel(_ nx: Int, _ ny: Int, _ scale: Double) -> [Double] {
            var ac: [Double] = []
            for cy in 0..<ny {
                var cx = cy > 0 ? 0 : 1
                while cx * ny < nx * (ny - cy) {
                    let nibble = (hash[acStart + (acIndex >> 1)] >> UInt8((acIndex & 1) << 2)) & 15
                    acIndex += 1
                    ac.append((Double(nibble) / 7.5 - 1) * scale)
                    cx += 1
                }
            }
            return ac
        }
        let lAC = decodeChannel(lx, ly, lScale)
        let pAC = decodeChannel(3, 3, pScale * 1.25)
        let qAC = decodeChannel(3, 3, qScale * 1.25)
        let aAC = hasAlpha ? decodeChannel(5, 5, aScale) : []

        // The size, from the approximate aspect ratio the header keeps.
        let ratio = Double(isLandscape ? limit : stored) / Double(isLandscape ? stored : limit)
        let w = Int(jsRound(ratio > 1 ? 32 : 32 * ratio))
        let h = Int(jsRound(ratio > 1 ? 32 / ratio : 32))
        guard w >= 1, h >= 1 else { return nil }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let nfx = max(lx, hasAlpha ? 5 : 3)
        let nfy = max(ly, hasAlpha ? 5 : 3)
        var fx = [Double](repeating: 0, count: nfx)
        var fy = [Double](repeating: 0, count: nfy)
        var i = 0
        for y in 0..<h {
            for x in 0..<w {
                var l = lDC, p = pDC, q = qDC, a = aDC
                for cx in 0..<nfx { fx[cx] = cos(Double.pi / Double(w) * (Double(x) + 0.5) * Double(cx)) }
                for cy in 0..<nfy { fy[cy] = cos(Double.pi / Double(h) * (Double(y) + 0.5) * Double(cy)) }

                var j = 0
                for cy in 0..<ly {
                    var cx = cy > 0 ? 0 : 1
                    let fy2 = fy[cy] * 2
                    while cx * ly < lx * (ly - cy) {
                        l += lAC[j] * fx[cx] * fy2
                        cx += 1
                        j += 1
                    }
                }

                j = 0
                for cy in 0..<3 {
                    var cx = cy > 0 ? 0 : 1
                    let fy2 = fy[cy] * 2
                    while cx < 3 - cy {
                        let f = fx[cx] * fy2
                        p += pAC[j] * f
                        q += qAC[j] * f
                        cx += 1
                        j += 1
                    }
                }

                if hasAlpha {
                    j = 0
                    for cy in 0..<5 {
                        var cx = cy > 0 ? 0 : 1
                        let fy2 = fy[cy] * 2
                        while cx < 5 - cy {
                            a += aAC[j] * fx[cx] * fy2
                            cx += 1
                            j += 1
                        }
                    }
                }

                let b = l - 2.0 / 3.0 * p
                let r = (3 * l - b + q) / 2
                let g = r - q
                rgba[i] = UInt8(max(0, 255 * min(1, r)))
                rgba[i + 1] = UInt8(max(0, 255 * min(1, g)))
                rgba[i + 2] = UInt8(max(0, 255 * min(1, b)))
                rgba[i + 3] = UInt8(max(0, 255 * min(1, a)))
                i += 4
            }
        }
        return (w, h, rgba)
    }

    /// JavaScript's `Math.round`: halves go up.
    private static func jsRound(_ value: Double) -> Double {
        (value + 0.5).rounded(.down)
    }
}
