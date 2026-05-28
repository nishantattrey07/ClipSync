import SwiftUI

public struct HistoryView: View {
    @ObservedObject var appState: AppState
    
    public init(appState: AppState) {
        self.appState = appState
    }
    
    public var body: some View {
        VStack(spacing: 0) {
            Text("Clipboard History")
                .font(.headline)
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .windowBackgroundColor))
            
            Divider()
            
            if appState.history.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 32))
                        .foregroundColor(.secondary)
                    Text("No history yet")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.vertical, 40)
            } else {
                List(appState.history) { item in
                    HistoryRow(item: item)
                }
                .listStyle(.sidebar)
            }
        }
        .frame(width: 300, height: 400)
    }
}

struct HistoryRow: View {
    let item: HistoryItem
    
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if let imageData = item.rawData, item.kind == "image", let nsImage = NSImage(data: imageData) {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 40, height: 40)
                    .cornerRadius(6)
                    .clipped()
            } else {
                Image(systemName: item.kind == "text" ? "text.alignleft" : "photo")
                    .font(.system(size: 16))
                    .foregroundColor(.accentColor)
                    .frame(width: 40, height: 40)
                    .background(Color.accentColor.opacity(0.1))
                    .cornerRadius(6)
            }
            
            VStack(alignment: .leading, spacing: 4) {
                Text(item.preview)
                    .font(.system(size: 13))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .foregroundColor(.primary)
                
                HStack {
                    Text(item.sourceDevice)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(item.isFromThisDevice ? .secondary : .accentColor)
                    
                    Text("•")
                        .foregroundColor(.secondary)
                    
                    Text(item.timestamp, style: .time)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
