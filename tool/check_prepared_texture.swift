import AVFoundation

@main struct CheckPreparedTexture {
  static func main() {
    for (transform, degrees) in [
      (CGAffineTransform.identity, Int64(0)),
      (CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0), 90),
      (CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 0, ty: 0), 180),
      (CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0), 270)
    ] {
      precondition(brightonTextureRotation(transform) == degrees)
    }
    print("PASS texture rotations preserve orientation without video composition")
    for transform in [
      CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 0, ty: 0),
      CGAffineTransform(scaleX: 2, y: 2),
      CGAffineTransform(a: 1, b: 0.5, c: 0, d: 1, tx: 0, ty: 0)
    ] { precondition(brightonTextureRotation(transform) == nil) }
    print("PASS mirrors scales and shears retain native composition")
    var buffer: CVPixelBuffer?
    precondition(CVPixelBufferCreate(kCFAllocatorDefault, 2, 2, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
    let pixel = buffer!
    let output = BrightonPreparedTexture()
    precondition(!output.capture(pixel, ptsMs: .nan, targetMs: 0))
    precondition(!output.capture(pixel, ptsMs: 300, targetMs: 0))
    precondition(output.receipt(generation: 1) == nil && output.provide() == nil)
    print("PASS target validation and no synthetic output")
    precondition(output.capture(pixel, ptsMs: 2000, targetMs: 2000))
    precondition(output.ready(target: 2000) && !output.ready(target: 6000))
    output.arm(generation: 1)
    precondition(output.receipt(generation: 1) == nil)
    precondition(output.provide() === pixel)
    precondition(output.provide() == nil)
    let receipt = output.receipt(generation: 1)!
    precondition(receipt["evidence"] as? String == "prepared_texture_buffer_provided")
    precondition((receipt["providedUptimeMs"] as! Double) >= (receipt["capturedUptimeMs"] as! Double))
    print("PASS one prepared buffer consumption")
    precondition(output.receipt(generation: 2) == nil)
    output.invalidate()
    precondition(!output.ready(target: 2000) && output.receipt(generation: 1) == nil && output.provide() == nil)
    print("PASS generation and revocation")
    output.armCold(generation: 3, target: 6000)
    output.observeCold(pixel, ptsMs: 0)
    precondition(output.receipt(generation: 3) == nil)
    output.observeCold(pixel, ptsMs: 6000)
    precondition(output.receipt(generation: 3)?["evidence"] as? String == "cold_texture_buffer_provided")
    precondition(output.provide() == nil)
    print("PASS cold output requires actual target buffer")
    precondition(output.capture(pixel, ptsMs: 0, targetMs: 0))
    precondition(output.receipt(generation: 3) == nil && output.provide() == nil)
    output.arm(generation: 4)
    precondition(output.provide() === pixel)
    precondition(output.receipt(generation: 4)?["evidence"] as? String == "prepared_texture_buffer_provided")
    print("PASS preparation resets old output ownership")
    precondition(output.capture(pixel, ptsMs: 0, targetMs: 0))
    precondition(!output.armPreparedCold(generation: 5, target: 1000))
    precondition(output.armPreparedCold(generation: 5, target: 0))
    precondition(output.receipt(generation: 5) == nil)
    precondition(output.provide() === pixel && output.provide() == nil)
    precondition(output.receipt(generation: 5)?["evidence"] as? String == "cold_texture_buffer_provided")
    output.invalidate()
    precondition(output.receipt(generation: 5) == nil && !output.armPreparedCold(generation: 6, target: 0))
    print("PASS selected cold capture waits for real raster consumption and preserves revocation")
  }
}
