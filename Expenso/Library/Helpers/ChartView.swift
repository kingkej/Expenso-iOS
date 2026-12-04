import SwiftUI
import Charts

/// Double is used only for plotting; exact labels retain Decimal values.
struct InsightsTrendChart: View {
    let buckets: [InsightsBucket]
    let currency: String
    let title: String
    let calendar: Calendar
    @Binding var selectedDate: Date?

    private var averageAmount: Double? {
        guard buckets.count > 1 else { return nil }
        let total = buckets.reduce(0.0) { $0 + NSDecimalNumber(decimal: $1.amount).doubleValue }
        guard total > 0 else { return nil }
        return total / Double(buckets.count)
    }

    private var maxDays: Int {
        buckets.map { $0.range(calendar: calendar).dayCount }.max() ?? 1
    }

    var body: some View {
        let selectedID = selectedBucket?.id
        let maxValue = NSDecimalNumber(decimal: buckets.map(\.amount).max() ?? 0).doubleValue
        Chart {
            if let average = averageAmount {
                RuleMark(y: .value("Average", average))
                    .foregroundStyle(.secondary.opacity(0.55))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .annotation(position: .top, alignment: .trailing, spacing: 2) {
                        Text("Avg")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
            }
            ForEach(buckets, id: \.id) { bucket in
                let span = bucket.endExclusive.timeIntervalSince(bucket.id)
                let inset = span * 0.16
                let amount = NSDecimalNumber(decimal: bucket.amount).doubleValue
                // Explicit bounds draw columns from zero, inside the same calendar
                // interval used for selection. xStart/xEnd/y BarMark draws dashes.
                RectangleMark(
                    xStart: .value("Period Start", bucket.id.addingTimeInterval(inset)),
                    xEnd: .value("Period End", bucket.endExclusive.addingTimeInterval(-inset)),
                    yStart: .value("\(title) in \(currency)", 0),
                    yEnd: .value("\(title) in \(currency)", amount)
                )
                .foregroundStyle(
                    LinearGradient(
                        colors: [Color.accentColor, Color.accentColor.opacity(0.68)],
                        startPoint: .top, endPoint: .bottom
                    )
                )
                .cornerRadius(4)
                .opacity(selectedID == nil || selectedID == bucket.id ? 1 : 0.3)
                .accessibilityLabel(bucket.range(calendar: calendar).formatted(calendar: calendar))
                .accessibilityValue(Money.format(bucket.amount, currency: currency))
            }
            if let selected = selectedBucket {
                RuleMark(x: .value("Selected Period", midpoint(selected)))
                    .foregroundStyle(.secondary.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
        }
        .chartXSelection(value: $selectedDate)
        .chartGesture { proxy in
            // A tap keeps the selected detail visible and does not capture
            // vertical scrolling in the surrounding ScrollView.
            SpatialTapGesture().onEnded { value in
                if let tapped: Date = proxy.value(atX: value.location.x),
                   let tappedBucket = buckets.first(where: { tapped >= $0.id && tapped < $0.endExclusive }) {
                    if selectedBucket?.id == tappedBucket.id {
                        selectedDate = nil
                    } else {
                        selectedDate = midpoint(tappedBucket)
                    }
                }
            }
        }
        .chartXScale(domain: (buckets.first?.id ?? .distantPast)...(buckets.last?.endExclusive ?? .distantFuture))
        .chartYScale(domain: 0...max(1, maxValue * 1.15))
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                    .foregroundStyle(.quaternary)
                AxisValueLabel {
                    if let amount = value.as(Double.self) {
                        Text(amount, format: .number.notation(.compactName))
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: axisBuckets.map(midpoint)) { value in
                AxisValueLabel(centered: true) {
                    if let date = value.as(Date.self), let bucket = buckets.first(where: { midpoint($0) == date }) {
                        Text(axisLabel(bucket))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(height: 190)
        .accessibilityRepresentation {
            // Keep every period selectable with VoiceOver without displaying
            // a second, duplicate table beneath the chart.
            VStack {
                ForEach(buckets) { bucket in
                    Button {
                        selectedDate = selectedID == bucket.id ? nil : midpoint(bucket)
                    } label: {
                        Text("\(bucket.range(calendar: calendar).formatted(calendar: calendar)), \(Money.format(bucket.amount, currency: currency)), \(bucket.count) transactions")
                    }
                    .accessibilityHint("Shows this period's total and a button to view its transactions")
                    .accessibilityAddTraits(selectedID == bucket.id ? .isSelected : [])
                }
            }
        }
    }

    private func midpoint(_ bucket: InsightsBucket) -> Date {
        bucket.id.addingTimeInterval(bucket.endExclusive.timeIntervalSince(bucket.id) / 2)
    }

    private var axisBuckets: [InsightsBucket] {
        guard buckets.count > 5 else { return buckets }
        return (0..<5).map { buckets[$0 * (buckets.count - 1) / 4] }
    }

    private func axisLabel(_ bucket: InsightsBucket) -> String {
        if maxDays == 1 {
            return bucket.id.formatted(.dateTime.month(.abbreviated).day())
        } else if maxDays <= 31 {
            return bucket.id.formatted(.dateTime.month(.abbreviated).year(.twoDigits))
        }
        return bucket.id.formatted(.dateTime.year())
    }

    private var selectedBucket: InsightsBucket? {
        guard let selectedDate else { return nil }
        return buckets.first { selectedDate >= $0.id && selectedDate < $0.endExclusive }
    }
}

struct InsightsCategoryChart: View {
    let categories: [InsightsCategoryTotal]
    let catalog: [ExpenseCategory]
    let currency: String
    @Binding var selectedID: String?
    @ScaledMetric(relativeTo: .caption) private var categoryRowHeight: CGFloat = 34
    @ScaledMetric(relativeTo: .caption) private var axisHeight: CGFloat = 26

    private var namesByID: [String: String] {
        Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0.name) })
    }

    var body: some View {
        let maxValue = NSDecimalNumber(decimal: categories.map(\.amount).max() ?? 0).doubleValue
        GeometryReader { geometry in
            let labelWidth = min(116, max(76, geometry.size.width * 0.34))
            Chart(categories, id: \.id) { category in
                BarMark(
                    x: .value("Amount in \(currency)", NSDecimalNumber(decimal: category.amount).doubleValue),
                    y: .value("Category", category.id),
                    width: .fixed(14)
                )
                .foregroundStyle(
                    LinearGradient(
                        colors: [Color.accentColor.opacity(0.75), Color.accentColor],
                        startPoint: .leading, endPoint: .trailing
                    )
                )
                .cornerRadius(5)
                .opacity(selectedID == nil || selectedID == category.id ? 1 : 0.3)
                .accessibilityLabel(name(category.id))
                .accessibilityValue(Money.format(category.amount, currency: currency))
            }
            .chartYScale(domain: categories.map(\.id))
            .chartXScale(domain: 0...max(1, maxValue * 1.08))
            .chartYSelection(value: $selectedID)
            .chartGesture { proxy in
                SpatialTapGesture().onEnded { value in
                    if let tapped: String = proxy.value(atY: value.location.y) {
                        selectedID = selectedID == tapped ? nil : tapped
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: categories.map(\.id)) { value in
                    AxisValueLabel(horizontalSpacing: 10) {
                        if let id = value.as(String.self) {
                            Text(name(id))
                                .font(.caption.weight(selectedID == id ? .semibold : .regular))
                                .foregroundStyle(selectedID == nil || selectedID == id ? .primary : .secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(width: labelWidth, alignment: .trailing)
                        }
                    }
                }
            }
            .chartXAxis {
                AxisMarks(position: .bottom, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                        .foregroundStyle(.quaternary)
                    AxisValueLabel {
                        if let amount = value.as(Double.self) {
                            Text(amount, format: .number.notation(.compactName))
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .frame(height: CGFloat(max(categories.count, 1)) * min(categoryRowHeight, 64) + min(axisHeight, 44))
        .accessibilityLabel("Ranked categories in \(currency)")
        .accessibilityHint("Category rows below show full names and open matching transactions.")
    }

    private func name(_ id: String) -> String {
        namesByID[id] ?? (id.isEmpty ? "Uncategorized" : getTransTagTitle(transTag: id))
    }
}
