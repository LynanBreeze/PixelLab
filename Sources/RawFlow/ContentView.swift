import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) var model
    @State private var viewer = ViewerState()
    @State private var overlayHeight: CGFloat = 0
    @State private var lastResize = Date.distantPast
    @AppStorage("scope.kinds") private var scopeKinds = "waveform,vectorscope"

    private let titleBarHeight: CGFloat = 36

    /// With a waveform or parade open the photo moves down out of its way.
    var avoidScopes: Bool {
        model.showScopes && model.selection.count == 1
            && scopeKinds.split(separator: ",").contains { $0 == "waveform" || $0 == "parade" }
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.12), Color(white: 0.05)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)

            VStack(spacing: 0) {
                titleBar
                Divider().opacity(0.35)
                workspace
            }
            .ignoresSafeArea(edges: .top)
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in lastResize = .now }
        .onAppear { model.installKeys(); model.restoreLibrary() }
        .onChange(of: model.renderSkip) { _, skip in
            RenderService.shared.skip = skip
            withAnimation(.smooth) { viewer.reset() }
            RenderService.shared.render(model.selectedItems)
        }
    }

    /// Dedicated top titlebar strip for window dragging, double-click fill/restore,
    /// and the sidebar toggle beside the macOS traffic lights.
    var titleBar: some View {
        ZStack {
            WindowChrome()
            HStack(spacing: 8) {
                libraryToggle
                Spacer()
            }
            .padding(.leading, 78)
            .padding(.trailing, 12)

            if let item = model.primarySelection, model.selection.count == 1 {
                Text(item.url.lastPathComponent)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 130)
                    .allowsHitTesting(false)
            }
        }
        .frame(height: titleBarHeight)
        .frame(maxWidth: .infinity)
    }

    var workspace: some View {
        ZStack {
            ZoomedPhoto()
            layout
            CropOverlay()
            PerspectiveOverlay()
            StraightenOverlay()
            DropperOverlay()
            MaskOverlay()
            HealOverlay()
            if let item = model.primarySelection, model.selection.count == 1, viewer.frame.width > 0 {
                PhotoOverlays(item: item)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { overlayHeight = $0 }
                    .padding(.top, 10).padding(.leading, viewer.frame.minX)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .coordinateSpace(name: "root")
        .environment(viewer)
    }

    /// Sits beside the traffic lights, like the sidebar button in Finder.
    var libraryToggle: some View {
        Button {
            withAnimation(.smooth(duration: 0.3)) { model.libraryCollapsed.toggle() }
        } label: {
            Image(systemName: "sidebar.left").font(.system(size: 13))
                .frame(width: 30, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(model.libraryCollapsed ? .primary : .secondary)
        .glassEffect(.regular.interactive(), in: .capsule)
        .help(model.libraryCollapsed ? L("显示图库") : L("隐藏图库"))
    }

    var layout: some View {
        HStack(spacing: 0) {
            if !model.libraryCollapsed {
                LibraryPanel().background(.ultraThinMaterial)
                    .transition(.move(edge: .leading).combined(with: .opacity))
                Divider()
            }
            // Center: photo with the chat bar floating at the bottom. The panel
            // sits beside it, so switching tabs never moves the photo.
            ZStack(alignment: .bottom) {
                Viewer()
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("root")) } action: { r in
                        // Panels opening or closing carry the photo along;
                        // a window resize must track the cursor with no lag.
                        let resizing = Date.now.timeIntervalSince(lastResize) < 0.25
                        withAnimation(resizing ? nil : .smooth(duration: 0.3)) {
                            viewer.frame = r
                            viewer.clamp()
                        }
                        let backingScale = NSApp?.keyWindow?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
                        RenderService.shared.updateViewportSize(r.size, backingScale: backingScale, items: model.selectedItems)
                    }
                    .padding(.top, avoidScopes ? max(12, overlayHeight + 16) : 12).padding(.horizontal, 16)
                    .padding(.bottom, model.agentOpen ? 96 : 16)
                if let stage = model.primarySelection?.renderStage {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(stage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(height: 36)
                    .padding(.bottom, model.agentOpen ? 68 : 0)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
                if model.agentOpen {
                    ChatBar().padding(.horizontal, 24).padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.15), value: model.primarySelection?.renderStage)
            .animation(.smooth(duration: 0.3), value: avoidScopes)
            .overlay(alignment: .top) { DropperBar().padding(.top, 14) }
            .animation(.smooth(duration: 0.3), value: model.dropperGroup)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 10) {
                if !model.panelCollapsed {
                    ToolPanel()
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
                SideRail()
            }
            .padding(.horizontal, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
