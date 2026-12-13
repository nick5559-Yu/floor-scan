import ARKit
import RealityKit
import SwiftUI
import CoreImage
import ImageIO
import UIKit

/// 小地圖用的快照
struct MapSnapshot {
    var missing: [CellKey] = []
    var covered: [CellKey] = []
    var cellSize: Float = 0.1
    var camera: SIMD2<Float>?
    var heading: SIMD2<Float>?
}

/// 掃描流程核心：AR 追蹤、地板偵測、覆蓋網格、拍照存檔
@MainActor
final class ScanSession: NSObject, ObservableObject {
    @Published var trackingText = "啟動中…"
    @Published var trackingOK = false
    @Published var floorY: Float?
    @Published var photoCount = 0
    @Published var coveragePercent = 0.0
    @Published var autoCapture = true
    @Published var hint: String?
    @Published var toast: String?
    @Published var map = MapSnapshot()
    @Published var isCapturing = false

    let project: ProjectHandle
    let hasLiDAR = ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)

    /// 自動拍照的門檻：這張照片至少要新增幾格（0.1 m 一格）
    static let minNewCellsForAuto = 15

    private weak var arView: ARView?
    private let grid: CoverageGrid
    private let overlayAnchor = AnchorEntity(world: .zero)
    private let missingEntity = ModelEntity()
    private let coveredEntity = ModelEntity()
    private let ciContext = CIContext()
    private let ioQueue = DispatchQueue(label: "floorscan.io", qos: .userInitiated)

    private var overlayDirty = false
    private var lastOverlay: TimeInterval = 0
    private var lastPlanes: TimeInterval = 0
    private var lastAuto: TimeInterval = 0
    private var lastMap: TimeInterval = 0
    private var lastCaptureTime: CFTimeInterval = 0
    private var prevPos: SIMD3<Float>?
    private var prevFwd: SIMD3<Float>?
    private var toastToken = 0
    private var floorCandidates: [Float] = []
    private var lastFloorCheck: TimeInterval = 0
    private var lastDepth: TimeInterval = 0

    init(project: ProjectHandle) {
        self.project = project
        self.grid = CoverageGrid(cellSize: project.model.cellSize)
        super.init()
        self.photoCount = project.model.photos.count
        self.map.cellSize = project.model.cellSize
    }

    // MARK: - 啟動 / 停止

    func start(on view: ARView) {
        arView = view
        view.session.delegate = self
        view.renderOptions.insert(.disableMotionBlur)
        overlayAnchor.addChild(missingEntity)
        overlayAnchor.addChild(coveredEntity)
        view.scene.addAnchor(overlayAnchor)

        guard ARWorldTrackingConfiguration.isSupported else {
            trackingText = "此裝置不支援 AR"
            return
        }
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal]
        if hasLiDAR { config.sceneReconstruction = .mesh }
        // LiDAR 深度：用來即時找出「看得到、但還沒拍清楚」的地板
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        if let format = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing {
            config.videoFormat = format
        }
        view.session.run(config)
        if !hasLiDAR { showToast("此裝置沒有 LiDAR，定位精度會較低") }
    }

    func stop() {
        arView?.session.pause()
        project.save()
    }

    // MARK: - 地板

    func setFloorFromCenter() {
        guard let y = raycastFloorAtCenter() else {
            showToast("找不到地板，請對準地板並緩慢移動後再試")
            return
        }
        setFloor(y: y, auto: false)
    }

    private func raycastFloorAtCenter() -> Float? {
        guard let arView else { return nil }
        let center = CGPoint(x: arView.bounds.midX, y: arView.bounds.midY)
        return arView.raycast(from: center, allowing: .estimatedPlane, alignment: .horizontal)
            .first?.worldTransform.columns.3.y
    }

    private func setFloor(y: Float, auto: Bool) {
        floorY = y
        project.model.floorY = y
        project.save()
        // 照片的投影範圍由地板高度決定，所以重新計算；已掃描區域由 LiDAR 重新累積
        grid.reset()
        grid.rebuildCovered(from: project.model.photos, floorY: y)
        floorCandidates.removeAll()
        overlayDirty = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showToast(auto ? "已自動偵測地板，開始連續掃描" : "地板已設定，開始連續掃描")
    }

    /// 鏡頭朝下、追蹤正常時，連續 3 次偵測到同一高度的地板就自動設定
    private func autoDetectFloor(camera: ARCamera) {
        guard case .normal = camera.trackingState else { return }
        let T = camera.transform
        let tilt = acos(max(-1, min(1, T.columns.2.y))) * 180 / Float.pi
        guard tilt < Geo.maxTilt, let y = raycastFloorAtCenter() else {
            floorCandidates.removeAll()
            return
        }
        let height = T.columns.3.y - y
        guard height > 0.4, height < 2.2 else {
            floorCandidates.removeAll()
            return
        }
        if let first = floorCandidates.first, abs(first - y) > 0.03 {
            floorCandidates.removeAll()
        }
        floorCandidates.append(y)
        if floorCandidates.count >= 3 {
            let avg = floorCandidates.reduce(0, +) / Float(floorCandidates.count)
            setFloor(y: avg, auto: true)
        }
    }

    // MARK: - 拍照

    func capture(manual: Bool) {
        guard let session = arView?.session, floorY != nil, !isCapturing else { return }
        isCapturing = true
        session.captureHighResolutionFrame { [weak self] frame, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let f = frame ?? self.arView?.session.currentFrame {
                    self.handleCaptured(f, manual: manual)
                }
                self.isCapturing = false
                self.lastCaptureTime = CACurrentMediaTime()
            }
        }
    }

    private func handleCaptured(_ frame: ARFrame, manual: Bool) {
        guard let floorY else { return }
        let cam = frame.camera
        guard case .normal = cam.trackingState else {
            if manual { showToast("追蹤不穩定，這張未儲存") }
            return
        }
        let size = SIMD2<Float>(Float(cam.imageResolution.width), Float(cam.imageResolution.height))
        switch Geo.footprint(K: cam.intrinsics, T: cam.transform, imageSize: size, floorY: floorY) {
        case .failure(let issue):
            if manual { showToast(issue.message) }
        case .success(let fp):
            let newCells = grid.countNew(fp.corners)
            if !manual && newCells < Self.minNewCellsForAuto / 2 { return }
            grid.markCovered(fp.corners)
            savePhoto(frame: frame, footprint: fp)
            overlayDirty = true
            UIImpactFeedbackGenerator(style: manual ? .medium : .light).impactOccurred()
            if manual { showToast("已拍第 \(photoCount) 張（新增 \(newCells) 格）") }
        }
    }

    private func savePhoto(frame: ARFrame, footprint fp: Footprint) {
        let cam = frame.camera
        let index = project.model.photos.count + 1
        let file = String(format: "IMG_%04d.jpg", index)
        let url = project.photosDir.appendingPathComponent(file)
        let record = PhotoRecord(file: file,
                                 width: Int(cam.imageResolution.width),
                                 height: Int(cam.imageResolution.height),
                                 intrinsics: cam.intrinsics.flat,
                                 transform: cam.transform.flat,
                                 timestamp: Date(),
                                 heightAboveFloor: fp.height,
                                 tiltDegrees: fp.tiltDegrees)
        project.model.photos.append(record)
        photoCount = project.model.photos.count
        project.save()

        let buffer = frame.capturedImage
        let ctx = ciContext
        ioQueue.async {
            let image = CIImage(cvPixelBuffer: buffer)
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            if let data = ctx.jpegRepresentation(of: image, colorSpace: colorSpace, options: [quality: 0.9]) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    // MARK: - 每一幀

    fileprivate func onFrame(_ frame: ARFrame) {
        let now = frame.timestamp
        updateTracking(frame.camera.trackingState)

        let T = frame.camera.transform
        let pos = SIMD3<Float>(T.columns.3.x, T.columns.3.y, T.columns.3.z)
        let fwd = -SIMD3<Float>(T.columns.2.x, T.columns.2.y, T.columns.2.z)

        if now - lastPlanes > 0.5 {
            lastPlanes = now
            updatePlanes(frame.anchors)
        }
        if now - lastDepth > 0.3, let depth = frame.sceneDepth {
            lastDepth = now
            markScannedFromDepth(depth, camera: frame.camera)
        }
        if overlayDirty && now - lastOverlay > 0.5 {
            lastOverlay = now
            overlayDirty = false
            rebuildOverlay()
            publishStats()
        }
        if now - lastMap > 0.25 {
            lastMap = now
            map.camera = SIMD2<Float>(pos.x, pos.z)
            map.heading = Self.phoneTopDirection(T)
        }

        guard floorY != nil else {
            hint = "鏡頭朝下對著地板，正在自動偵測地板…"
            if now - lastFloorCheck > 0.3 {
                lastFloorCheck = now
                autoDetectFloor(camera: frame.camera)
            }
            return
        }
        guard autoCapture else {
            hint = "已暫停，按「繼續」恢復連續掃描"
            return
        }
        guard now - lastAuto > 0.4 else { return }
        lastAuto = now
        evaluateAuto(frame: frame, pos: pos, fwd: fwd)
        prevPos = pos
        prevFwd = fwd
    }

    /// 直拿手機時，手機頂端在地板上指向的方向（ARKit 相機座標的 -x）
    private static func phoneTopDirection(_ T: simd_float4x4) -> SIMD2<Float>? {
        let v = SIMD2<Float>(-T.columns.0.x, -T.columns.0.z)
        return simd_length(v) > 0.1 ? simd_normalize(v) : nil
    }

    /// 直拿手機時，螢幕右側在地板上指向的方向（ARKit 相機座標的 +y）
    private static func phoneRightDirection(_ T: simd_float4x4) -> SIMD2<Float>? {
        let v = SIMD2<Float>(T.columns.1.x, T.columns.1.z)
        return simd_length(v) > 0.1 ? simd_normalize(v) : nil
    }

    /// 用 LiDAR 深度把鏡頭目前看得到的地板標記為「已掃到」，沒拍清楚的就會顯示紅色
    private func markScannedFromDepth(_ depth: ARDepthData, camera: ARCamera) {
        guard let floorY, case .normal = camera.trackingState else { return }
        let depthMap = depth.depthMap
        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(depthMap) else { return }
        let w = CVPixelBufferGetWidth(depthMap)
        let h = CVPixelBufferGetHeight(depthMap)
        let rowBytes = CVPixelBufferGetBytesPerRow(depthMap)

        var confBase: UnsafeMutableRawPointer?
        var confRowBytes = 0
        let confMap = depth.confidenceMap
        if let confMap {
            CVPixelBufferLockBaseAddress(confMap, .readOnly)
            confBase = CVPixelBufferGetBaseAddress(confMap)
            confRowBytes = CVPixelBufferGetBytesPerRow(confMap)
        }
        defer { if let confMap { CVPixelBufferUnlockBaseAddress(confMap, .readOnly) } }

        let K = camera.intrinsics
        let T = camera.transform
        let sx = Float(camera.imageResolution.width) / Float(w)
        let sy = Float(camera.imageResolution.height) / Float(h)
        let fx = K[0][0], fy = K[1][1], cx = K[2][0], cy = K[2][1]

        var cells = Set<CellKey>()
        let step = 6
        for v in stride(from: step / 2, to: h, by: step) {
            let row = base.advanced(by: v * rowBytes).assumingMemoryBound(to: Float32.self)
            let confRow = confBase?.advanced(by: v * confRowBytes).assumingMemoryBound(to: UInt8.self)
            for u in stride(from: step / 2, to: w, by: step) {
                let d = row[u]
                guard d > 0.2, d < 4.0 else { continue }
                if let confRow, confRow[u] < 1 { continue } // 只用中、高信心的點
                let px = (Float(u) + 0.5) * sx
                let py = (Float(v) + 0.5) * sy
                let local = SIMD4<Float>((px - cx) / fx * d, -(py - cy) / fy * d, -d, 1)
                let world = T * local
                guard abs(world.y - floorY) < 0.15 else { continue }
                cells.insert(grid.key(x: world.x, z: world.z))
            }
        }
        if grid.addScanned(cells) > 0 { overlayDirty = true }
    }

    /// 最近的紅色區域在哪個方向、多遠
    private func directionHint(transform T: simd_float4x4) -> String? {
        let missing = grid.missing
        guard !missing.isEmpty else { return nil }
        let p = SIMD2<Float>(T.columns.3.x, T.columns.3.z)
        var best: SIMD2<Float>?
        var bestDist = Float.greatestFiniteMagnitude
        for c in missing {
            let d = simd_distance(grid.center(of: c), p)
            if d < bestDist { bestDist = d; best = grid.center(of: c) }
        }
        guard let target = best else { return nil }
        if bestDist < 0.6 { return "紅色區域就在附近，鏡頭對準它" }
        let dist = String(format: "%.1f m", bestDist)
        guard let top = Self.phoneTopDirection(T), let right = Self.phoneRightDirection(T) else {
            return "最近的紅色區域約 \(dist)，請看小地圖"
        }
        let dir = simd_normalize(target - p)
        let f = simd_dot(dir, top), r = simd_dot(dir, right)
        let name: String
        if f > 0.87 { name = "前方" }
        else if f < -0.87 { name = "後方" }
        else if f >= 0 { name = r > 0 ? "右前方" : "左前方" }
        else { name = r > 0 ? "右後方" : "左後方" }
        return "最近的紅色區域：\(name) \(dist)"
    }

    private func evaluateAuto(frame: ARFrame, pos: SIMD3<Float>, fwd: SIMD3<Float>) {
        guard let floorY else { return }
        guard case .normal = frame.camera.trackingState else { hint = nil; return }
        let cam = frame.camera
        let size = SIMD2<Float>(Float(cam.imageResolution.width), Float(cam.imageResolution.height))
        switch Geo.footprint(K: cam.intrinsics, T: cam.transform, imageSize: size, floorY: floorY) {
        case .failure(let issue):
            hint = issue.message
        case .success(let fp):
            let newCells = grid.countNew(fp.corners)
            if newCells < Self.minNewCellsForAuto {
                hint = directionHint(transform: cam.transform) ?? "此處已拍好，往新的區域移動以擴大範圍"
                return
            }
            let steady: Bool
            if let pp = prevPos, let pf = prevFwd {
                steady = simd_distance(pp, pos) < 0.05 && simd_dot(pf, fwd) > 0.998
            } else {
                steady = false
            }
            if !steady {
                hint = "請放慢速度、保持手機平穩"
            } else if !isCapturing && CACurrentMediaTime() - lastCaptureTime > 0.6 {
                hint = nil
                capture(manual: false)
            }
        }
    }

    private func updateTracking(_ state: ARCamera.TrackingState) {
        let text: String
        let ok: Bool
        switch state {
        case .normal:
            text = "追蹤正常"; ok = true
        case .notAvailable:
            text = "追蹤無法使用"; ok = false
        case .limited(let reason):
            ok = false
            switch reason {
            case .initializing: text = "初始化中，請緩慢移動手機"
            case .excessiveMotion: text = "移動太快，請放慢"
            case .insufficientFeatures: text = "畫面特徵不足，請增加光線"
            case .relocalizing: text = "重新定位中"
            @unknown default: text = "追蹤受限"
            }
        }
        if text != trackingText { trackingText = text }
        if ok != trackingOK { trackingOK = ok }
    }

    private func updatePlanes(_ anchors: [ARAnchor]) {
        let planes = anchors.compactMap { $0 as? ARPlaneAnchor }.filter { $0.alignment == .horizontal }
        if floorY == nil, let floorPlane = planes.first(where: { plane in
            if case .floor = plane.classification { return true }
            return false
        }) {
            setFloor(y: floorPlane.transform.columns.3.y, auto: true)
        }
        guard let floorY else { return }
        var added = 0
        for p in planes where abs(p.transform.columns.3.y - floorY) < 0.12 {
            let poly: [SIMD2<Float>] = p.geometry.boundaryVertices.map { v in
                let w = p.transform * SIMD4<Float>(v.x, v.y, v.z, 1)
                return SIMD2<Float>(w.x, w.z)
            }
            added += grid.markScanned(poly)
        }
        if added > 0 { overlayDirty = true }
    }

    // MARK: - AR 疊加的紅綠格

    private func rebuildOverlay() {
        guard let floorY else {
            missingEntity.model = nil
            coveredEntity.model = nil
            return
        }
        let y = floorY + 0.01
        missingEntity.model = makeModel(cells: grid.missing, y: y, color: .systemRed, opacity: 0.45)
        coveredEntity.model = makeModel(cells: grid.covered, y: y, color: .systemGreen, opacity: 0.25)
    }

    private func makeModel(cells: Set<CellKey>, y: Float, color: UIColor, opacity: Float) -> ModelComponent? {
        guard !cells.isEmpty else { return nil }
        let s = grid.cellSize
        let gap = s * 0.08
        var positions: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        positions.reserveCapacity(cells.count * 4)
        indices.reserveCapacity(cells.count * 6)
        for c in cells {
            let x0 = Float(c.i) * s + gap, x1 = Float(c.i + 1) * s - gap
            let z0 = Float(c.j) * s + gap, z1 = Float(c.j + 1) * s - gap
            let base = UInt32(positions.count)
            positions.append(SIMD3<Float>(x0, y, z0))
            positions.append(SIMD3<Float>(x1, y, z0))
            positions.append(SIMD3<Float>(x1, y, z1))
            positions.append(SIMD3<Float>(x0, y, z1))
            // 逆時針（從上往下看）使法向量朝上
            indices.append(contentsOf: [base, base + 2, base + 1, base, base + 3, base + 2])
        }
        var desc = MeshDescriptor(name: "cells")
        desc.positions = MeshBuffers.Positions(positions)
        desc.primitives = .triangles(indices)
        guard let mesh = try? MeshResource.generate(from: [desc]) else { return nil }
        var material = UnlitMaterial(color: color)
        material.blending = .transparent(opacity: PhysicallyBasedMaterial.Opacity(scale: opacity))
        return ModelComponent(mesh: mesh, materials: [material])
    }

    private func publishStats() {
        coveragePercent = grid.coverage * 100
        map.missing = Array(grid.missing)
        map.covered = Array(grid.covered)
        map.cellSize = grid.cellSize
    }

    func showToast(_ text: String) {
        toastToken += 1
        let token = toastToken
        toast = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if self?.toastToken == token { self?.toast = nil }
        }
    }
}

extension ScanSession: ARSessionDelegate {
    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        // delegateQueue 未指定時 ARKit 在主執行緒回呼
        MainActor.assumeIsolated { self.onFrame(frame) }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let message = error.localizedDescription
        MainActor.assumeIsolated { self.trackingText = "AR 錯誤：\(message)" }
    }
}
