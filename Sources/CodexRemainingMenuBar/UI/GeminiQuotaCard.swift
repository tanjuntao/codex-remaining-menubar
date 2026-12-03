import SwiftUI

struct GeminiQuotaCard: View {
    let snapshot: GeminiQuotaSnapshot

    var body: some View {
        let geminiPools = snapshot.geminiPools
        let primaryPools = geminiPools.isEmpty ? snapshot.pools : geminiPools
        let otherPools = geminiPools.isEmpty ? [] : snapshot.otherPools

        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Gemini 剩余额度")
                    .font(.callout.weight(.semibold))
                if snapshot.source == .cli {
                    Text("来源：Antigravity CLI")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let email = snapshot.accountEmail {
                    Text(email)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(primaryPools) { pool in
                poolRows(pool, showName: primaryPools.count > 1 || geminiPools.isEmpty)
            }

            if !otherPools.isEmpty {
                Divider()
                Text("其他模型池")
                    .font(.callout.weight(.semibold))
                ForEach(otherPools) { pool in
                    poolRows(pool, showName: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        }
    }

    private func poolRows(_ pool: QuotaPool, showName: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if showName {
                Text(pool.displayName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            ForEach(pool.windows) { window in
                windowRow(window)
            }
        }
    }

    private func windowRow(_ window: QuotaWindow) -> some View {
        let remaining = window.remainingPercent
        let color = color(for: remaining)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(window.label)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("剩余 \(remaining)%")
                    .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(color)
            }
            ProgressView(value: Double(remaining), total: 100)
                .tint(color)
            Text("已使用 \(window.usedPercent)%")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(window.resetsAt.map { "重置：\(resetDescription($0))（本机时间）" } ?? "重置时间暂不可用")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func color(for remaining: Int) -> Color {
        if remaining <= 10 { return .red }
        if remaining <= 30 { return .orange }
        return .accentColor
    }

    private func resetDescription(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd EEE HH:mm"
        return formatter.string(from: date)
    }
}
