import SwiftUI
import UIKit
import AVFoundation
import PhotosUI
import UniformTypeIdentifiers

struct PickedVideo: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { video in
            SentTransferredFile(video.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mp4" : received.file.pathExtension
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("clip_\(UUID().uuidString).\(ext)")
            if FileManager.default.fileExists(atPath: copy.path) {
                try FileManager.default.removeItem(at: copy)
            }
            try FileManager.default.copyItem(at: received.file, to: copy)
            return Self(url: copy)
        }
    }
}

struct PlayerSurfaceView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }

    final class PlayerContainerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

struct ContentView: View {
    @StateObject private var engine = VideoEngine()
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var activeSheet: ActiveToolSheet?
    @State private var showAudioPicker = false
    @State private var exportPreset: ExportPresetOption = .p1080
    @State private var exportFPS: ExportFrameRate = .fps60
    @State private var newTextInput = ""
    @State private var newTextYPosition: Double = 0.2

    enum ActiveToolSheet: String, Identifiable {
        case speed, filters, color, transitions, zoom, text, export
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            previewArea
            playbackControls
            timelineArea
            bottomToolbar
        }
        .background(Color.black.ignoresSafeArea())
        .onChange(of: selectedPhotoItems) { _, items in
            Task {
                for item in items {
                    if let picked = try? await item.loadTransferable(type: PickedVideo.self) {
                        await engine.addVideo(url: picked.url)
                    }
                }
                selectedPhotoItems.removeAll()
            }
        }
        .fileImporter(isPresented: $showAudioPicker, allowedContentTypes: [.audio]) { result in
            if case .success(let url) = result {
                let copy = FileManager.default.temporaryDirectory
                    .appendingPathComponent("audio_\(UUID().uuidString)_\(url.lastPathComponent)")
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    if FileManager.default.fileExists(atPath: copy.path) {
                        try FileManager.default.removeItem(at: copy)
                    }
                    try FileManager.default.copyItem(at: url, to: copy)
                    engine.audioURL = copy
                    Task { await engine.rebuildPreview(seekTo: engine.currentTime) }
                } catch {
                    engine.statusMessage = "Не удалось импортировать аудио: \(error.localizedDescription)"
                }
            }
        }
        .sheet(item: $activeSheet) { sheet in
            toolSheet(sheet)
                .preferredColorScheme(.dark)
                .presentationDetents([.height(360)])
                .presentationBackground(Color(white: 0.1))
        }
        .alert("ClipCut", isPresented: Binding(
            get: { engine.statusMessage != nil },
            set: { if !$0 { engine.statusMessage = nil } }
        )) {
            Button("ОК", role: .cancel) {}
        } message: {
            Text(engine.statusMessage ?? "")
        }
    }

    // Верхняя панель: заголовок + Экспорт
    private var topBar: some View {
        HStack {
            Text("ClipCut")
                .font(.headline.bold())
                .foregroundStyle(.white)
            Spacer()
            Button {
                activeSheet = .export
            } label: {
                Text(engine.isExporting ? "\(Int(engine.exportProgress * 100))%" : "Экспорт")
                    .font(.subheadline.bold())
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(engine.clips.isEmpty ? Color.gray.opacity(0.4) : Color.cyan)
                    .foregroundStyle(.black)
                    .clipShape(Capsule())
            }
            .disabled(engine.clips.isEmpty || engine.isExporting)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // Окно превью (чистый слой AVPlayerLayer, текст рисуется прямо композитором)
    private var previewArea: some View {
        ZStack {
            Color(white: 0.06)
            if engine.clips.isEmpty {
                PhotosPicker(selection: $selectedPhotoItems, matching: .videos) {
                    VStack(spacing: 12) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 48))
                            .foregroundStyle(.cyan)
                        Text("Добавить видео для монтажа")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text("Без подписки и водяных знаков")
                            .font(.caption)
                            .foregroundStyle(.gray)
                    }
                }
            } else {
                PlayerSurfaceView(player: engine.player)
                    .aspectRatio(9 / 16, contentMode: .fit)
                    .clipped()
                    .onTapGesture {
                        engine.togglePlay()
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // Кнопка Play + таймкод + добавление ещё клипов
    private var playbackControls: some View {
        HStack(spacing: 18) {
            HStack(spacing: 0) {
                Text(formatTime(engine.currentTime))
                    .foregroundStyle(.white)
                Text(" / \(formatTime(engine.totalDuration))")
                    .foregroundStyle(.gray)
            }
            .font(.caption.monospacedDigit())
            Spacer()
            Button { engine.togglePlay() } label: {
                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title2)
                    .foregroundStyle(.white)
            }
            Spacer()
            PhotosPicker(selection: $selectedPhotoItems, matching: .videos) {
                Image(systemName: "plus.square.fill")
                    .font(.title3)
                    .foregroundStyle(.cyan)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(white: 0.08))
    }

    // Таймлайн с клипами, значками переходов и ползунком
    private var timelineArea: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(engine.clips.enumerated()), id: \.element.id) { index, clip in
                        let isSelected = clip.id == engine.selectedClipID
                        Button {
                            engine.selectedClipID = clip.id
                        } label: {
                            ZStack(alignment: .bottomLeading) {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(isSelected ? Color.cyan.opacity(0.35) : Color(white: 0.22))
                                    .frame(width: max(62, clip.timelineDuration * 36), height: 56)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(isSelected ? Color.white : Color.clear, lineWidth: 2)
                                    )
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(String(format: "%.1fс", clip.timelineDuration))
                                        .font(.caption2.bold())
                                    if clip.speed != 1.0 || clip.filter != .none || !clip.colorCorrection.isDefault {
                                        let badge = [
                                            clip.speed != 1.0 ? String(format: "%.2gx", clip.speed) : "",
                                            clip.filter != .none ? clip.filter.rawValue : "",
                                            !clip.colorCorrection.isDefault ? "Цвет" : ""
                                        ].filter { !$0.isEmpty }.joined(separator: " ")
                                        Text(badge)
                                            .font(.system(size: 9))
                                            .lineLimit(1)
                                    }
                                }
                                .foregroundStyle(.white)
                                .padding(5)
                            }
                        }

                        if index < engine.clips.count - 1 {
                            Button {
                                engine.selectedClipID = clip.id
                                activeSheet = .transitions
                            } label: {
                                Image(systemName: clip.transitionOut == .none ? "square.split.2x1" : "sparkles")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(clip.transitionOut == .none ? .gray : .black)
                                    .frame(width: 22, height: 22)
                                    .background(clip.transitionOut == .none ? Color(white: 0.18) : Color.cyan)
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
            }

            if engine.totalDuration > 0 {
                Slider(
                    value: Binding(
                        get: { engine.currentTime },
                        set: { engine.seek(to: $0) }
                    ),
                    in: 0...max(0.1, engine.totalDuration)
                )
                .tint(.cyan)
                .padding(.horizontal, 16)
            }

            if engine.audioURL != nil {
                HStack(spacing: 10) {
                    Image(systemName: "music.note").foregroundStyle(.green)
                    Text("Аудио")
                        .font(.caption2)
                        .foregroundStyle(.green)
                    Slider(value: $engine.audioVolume, in: 0...1)
                        .tint(.green)
                    Button("Применить") {
                        Task { await engine.rebuildPreview(seekTo: engine.currentTime) }
                    }
                    .font(.caption2)
                    .foregroundStyle(.cyan)
                    Button("Убрать") {
                        engine.audioURL = nil
                        Task { await engine.rebuildPreview(seekTo: engine.currentTime) }
                    }
                    .font(.caption2)
                    .foregroundStyle(.red)
                }
                .padding(.horizontal, 16)
            }
        }
        .padding(.vertical, 10)
        .background(Color(white: 0.05))
    }

    // Нижняя панель инструментов в стиле CapCut
    private var bottomToolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 22) {
                toolButton("scissors", "Разделить") {
                    Task { await engine.splitSelectedClipAtPlayhead() }
                }
                toolButton("trash", "Удалить") {
                    Task { await engine.deleteSelectedClip() }
                }
                toolButton("gauge.with.dots.needle.67percent", "Скорость") {
                    activeSheet = .speed
                }
                toolButton("camera.filters", "Фильтры") {
                    activeSheet = .filters
                }
                toolButton("slider.horizontal.3", "Цвет") {
                    activeSheet = .color
                }
                toolButton("square.2.layers.3d.top.filled", "Переход") {
                    activeSheet = .transitions
                }
                toolButton("plus.magnifyingglass", "Зум") {
                    activeSheet = .zoom
                }
                toolButton("textformat", "Текст") {
                    activeSheet = .text
                }
                toolButton("music.note", "Звук") {
                    showAudioPicker = true
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .background(Color(white: 0.09))
    }

    private func toolButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        let isDisabled = engine.clips.isEmpty && icon != "music.note"
        return Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 19))
                Text(title)
                    .font(.caption2)
            }
            .foregroundStyle(isDisabled ? .gray : .white)
        }
        .disabled(isDisabled)
    }

    @ViewBuilder
    private func toolSheet(_ sheet: ActiveToolSheet) -> some View {
        VStack(spacing: 16) {
            switch sheet {
            case .speed:
                Text("Скорость клипа").font(.headline).foregroundStyle(.white)
                HStack(spacing: 10) {
                    ForEach([0.5, 0.75, 1.0, 1.5, 2.0], id: \.self) { val in
                        let isActive = abs((engine.selectedClip?.speed ?? 1.0) - val) < 0.01
                        Button("\(String(format: "%.2g", val))x") {
                            Task { await engine.updateSelected { $0.speed = val } }
                            activeSheet = nil
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(isActive ? Color.cyan : Color.white.opacity(0.15))
                        .foregroundStyle(isActive ? .black : .white)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }

            case .filters:
                Text("Фильтры").font(.headline).foregroundStyle(.white)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(VideoFilter.allCases) { f in
                            let isActive = engine.selectedClip?.filter == f
                            Button(f.rawValue) {
                                Task { await engine.updateSelected { $0.filter = f } }
                                activeSheet = nil
                            }
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .background(isActive ? Color.cyan : Color.cyan.opacity(0.22))
                            .foregroundStyle(isActive ? .black : .white)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }
                    .padding(.horizontal)
                }

            case .color:
                ScrollView {
                    VStack(spacing: 10) {
                        Text("Цветокоррекция").font(.headline).foregroundStyle(.white)
                        colorSlider("Экспозиция", value: colorBinding(\.exposure), range: -2...2)
                        colorSlider("Яркость", value: colorBinding(\.brightness), range: -0.5...0.5)
                        colorSlider("Контраст", value: colorBinding(\.contrast), range: 0.5...1.5)
                        colorSlider("Насыщенность", value: colorBinding(\.saturation), range: 0...2)
                        colorSlider("Температура", value: colorBinding(\.temperature), range: -1...1)
                        colorSlider("Виньетка", value: colorBinding(\.vignette), range: 0...1)
                        colorSlider("Резкость", value: colorBinding(\.sharpen), range: 0...1)
                        HStack(spacing: 16) {
                            Button("Сбросить") {
                                Task { await engine.updateSelected { $0.colorCorrection = ColorCorrection() } }
                            }
                            .foregroundStyle(.red)
                            Button("Применить") {
                                Task { await engine.rebuildPreview(seekTo: engine.currentTime) }
                                activeSheet = nil
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.cyan)
                        }
                        .padding(.top, 4)
                    }
                    .padding(.horizontal)
                }

            case .transitions:
                Text("Переход после выбранного клипа").font(.headline).foregroundStyle(.white)
                if let idx = engine.selectedClipIndex, idx >= engine.clips.count - 1 {
                    Text("Чтобы добавить переход, добавь ещё один клип или раздели текущий.")
                        .font(.caption)
                        .foregroundStyle(.gray)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(TransitionType.allCases) { t in
                                let isActive = engine.selectedClip?.transitionOut == t
                                Button(t.rawValue) {
                                    Task { await engine.updateSelected { $0.transitionOut = t } }
                                }
                                .padding(.horizontal, 14).padding(.vertical, 10)
                                .background(isActive ? Color.cyan : Color.white.opacity(0.15))
                                .foregroundStyle(isActive ? .black : .white)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                        }
                        .padding(.horizontal)
                    }
                    HStack {
                        Text("Длительность: \(String(format: "%.1fс", engine.selectedClip?.transitionDuration ?? 0.5))")
                            .font(.caption)
                            .foregroundStyle(.white)
                        Slider(
                            value: Binding(
                                get: { engine.selectedClip?.transitionDuration ?? 0.5 },
                                set: { val in
                                    if let idx = engine.selectedClipIndex {
                                        engine.clips[idx].transitionDuration = val
                                    }
                                }
                            ),
                            in: 0.2...1.5,
                            step: 0.1
                        )
                        .tint(.cyan)
                    }
                    .padding(.horizontal)
                    Button("Применить") {
                        Task { await engine.rebuildPreview(seekTo: engine.currentTime) }
                        activeSheet = nil
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                }

            case .zoom:
                Text("Масштаб кадра").font(.headline).foregroundStyle(.white)
                HStack(spacing: 12) {
                    ForEach([1.0, 1.15, 1.3, 1.5, 2.0], id: \.self) { z in
                        let isActive = abs((engine.selectedClip?.zoom ?? 1.0) - z) < 0.01
                        Button("\(Int(z * 100))%") {
                            Task { await engine.updateSelected { $0.zoom = z } }
                            activeSheet = nil
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(isActive ? Color.cyan : Color.white.opacity(0.15))
                        .foregroundStyle(isActive ? .black : .white)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }

            case .text:
                ScrollView {
                    VStack(spacing: 12) {
                        Text("Добавить текст (на 3 сек)").font(.headline).foregroundStyle(.white)
                        TextField("Введи подпись...", text: $newTextInput)
                            .textFieldStyle(.roundedBorder)
                        Picker("Позиция", selection: $newTextYPosition) {
                            Text("Низ").tag(0.2)
                            Text("Центр").tag(0.5)
                            Text("Верх").tag(0.8)
                        }
                        .pickerStyle(.segmented)
                        Button("Наложить с текущего места") {
                            let trimmed = newTextInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            engine.textOverlays.append(
                                TextOverlayItem(
                                    text: trimmed,
                                    startTime: engine.currentTime,
                                    duration: 3.0,
                                    yPosition: newTextYPosition
                                )
                            )
                            newTextInput = ""
                            Task { await engine.rebuildPreview(seekTo: engine.currentTime) }
                            activeSheet = nil
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)

                        if !engine.textOverlays.isEmpty {
                            Divider().background(Color.white.opacity(0.2))
                            ForEach(engine.textOverlays) { item in
                                HStack {
                                    Text("\(item.text) (\(formatTime(item.startTime)))")
                                        .font(.caption)
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Spacer()
                                    Button {
                                        engine.textOverlays.removeAll { $0.id == item.id }
                                        Task { await engine.rebuildPreview(seekTo: engine.currentTime) }
                                    } label: {
                                        Image(systemName: "trash").foregroundStyle(.red)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal)
                }

            case .export:
                Text("Параметры экспорта").font(.headline).foregroundStyle(.white)
                Picker("Разрешение", selection: $exportPreset) {
                    ForEach(ExportPresetOption.allCases) { opt in
                        Text(opt.rawValue).tag(opt)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                Picker("Частота кадров", selection: $exportFPS) {
                    ForEach(ExportFrameRate.allCases) { rate in
                        Text(rate.label).tag(rate)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                Text("Экспорт HEVC без водяного знака прямо в Фото")
                    .font(.caption2)
                    .foregroundStyle(.gray)
                Button("Сохранить в Фото") {
                    activeSheet = nil
                    Task { await engine.exportVideo(preset: exportPreset, fps: exportFPS) }
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
            }
            Spacer()
        }
        .padding(.top, 20)
    }

    private func colorBinding(_ keyPath: WritableKeyPath<ColorCorrection, Double>) -> Binding<Double> {
        Binding(
            get: { engine.selectedClip?.colorCorrection[keyPath: keyPath] ?? 0 },
            set: { val in
                if let idx = engine.selectedClipIndex {
                    engine.clips[idx].colorCorrection[keyPath: keyPath] = val
                }
            }
        )
    }

    private func colorSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title)
                .font(.caption)
                .foregroundStyle(.white)
                .frame(width: 105, alignment: .leading)
            Slider(value: value, in: range).tint(.cyan)
            Text(String(format: "%.2f", value.wrappedValue))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.gray)
                .frame(width: 38, alignment: .trailing)
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "00:00" }
        let s = max(0, Int(seconds))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
