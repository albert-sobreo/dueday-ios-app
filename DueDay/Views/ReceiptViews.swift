import SwiftUI
import SwiftData
import PhotosUI

/// Pick a receipt photo (such as a GCash or Maya confirmation screenshot), preview it, and remove it.
struct ReceiptPickerRow: View {
    @Binding var receiptData: Data?

    @State private var pickerItem: PhotosPickerItem?
    @State private var viewing = false

    private var image: UIImage? { receiptData.flatMap(UIImage.init(data:)) }

    var body: some View {
        HStack(spacing: 14) {
            Button { if image != nil { viewing = true } } label: {
                Group {
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: "doc.text.image")
                            .font(.title2)
                            .foregroundStyle(Theme.accent)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Theme.accent.opacity(0.1))
                    }
                }
                .frame(width: 64, height: 64)
                .clipShape(.rect(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            .disabled(image == nil)
            .accessibilityLabel(image == nil ? "No receipt" : "View receipt")

            VStack(alignment: .leading, spacing: 8) {
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Label(receiptData == nil ? "Add receipt" : "Change receipt", systemImage: "photo")
                        .font(.outfit(15, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 40)
                        .background(Theme.accent.opacity(0.1), in: .capsule)
                }
                if receiptData != nil {
                    Button("Remove receipt", role: .destructive) { receiptData = nil }
                        .font(.outfit(14))
                        .foregroundStyle(Theme.danger)
                }
            }
            Spacer(minLength: 0)
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let picked = UIImage(data: data) {
                    // Screenshots are tall, so allow a longer side than a scanned bill gets.
                    receiptData = picked.attachmentData(maxSide: 2200, quality: 0.75)
                }
                pickerItem = nil
            }
        }
        .fullScreenCover(isPresented: $viewing) {
            if let image { ImageViewer(image: image, title: String(localized: "Receipt")) }
        }
    }
}

/// A full-screen photo that can be pinched to zoom and shared.
struct ImageViewer: View {
    let image: UIImage
    let title: String

    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                ScrollView([.horizontal, .vertical], showsIndicators: false) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: proxy.size.width * scale, height: proxy.size.height * scale)
                }
                .gesture(
                    MagnifyGesture()
                        .onChanged { value in scale = min(max(lastScale * value.magnification, 1), 5) }
                        .onEnded { _ in lastScale = scale }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.snappy) { scale = scale > 1 ? 1 : 2.5 }
                    lastScale = scale
                }
            }
            .background(Color.black)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(
                        item: Image(uiImage: image),
                        preview: SharePreview(title, image: Image(uiImage: image))
                    )
                }
            }
        }
    }
}

/// One paid bill: what was paid, how, and the receipt, which can be added or changed later.
struct PaymentDetailSheet: View {
    let instance: BillInstance

    @Environment(\.dismiss) private var dismiss
    @State private var receiptData: Data?
    @State private var viewingScan = false

    private var payment: Payment? { instance.latestPayment }
    private var scanImage: UIImage? { instance.attachment.flatMap(UIImage.init(data:)) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    FormCard(title: "Payment", symbol: "checkmark.seal") {
                        if let payment {
                            row("Amount paid", payment.amountPaid.currencyString)
                            row("Date paid", payment.paidDate.formatted(date: .abbreviated, time: .omitted))
                            row("Due", instance.dueDate.formatted(date: .abbreviated, time: .omitted))
                            if let method = payment.choice { row("Paid with", method.title) }
                            if let reference = payment.referenceNumber, !reference.isEmpty {
                                row("Reference no.", reference)
                            }
                            if let note = payment.note, !note.isEmpty { row("Note", note) }
                        } else {
                            Text("This bill is marked paid, but no payment details were saved.")
                                .font(.outfit(15))
                                .foregroundStyle(Theme.mutedInk)
                        }
                    }

                    if payment != nil {
                        FormCard(
                            title: "Receipt",
                            symbol: "doc.text.image",
                            footer: "A screenshot of the confirmation or a photo of the paper receipt. It stays with this payment."
                        ) {
                            ReceiptPickerRow(receiptData: $receiptData)
                        }
                    }

                    if let scanImage {
                        FormCard(title: "Scanned bill", symbol: "doc.viewfinder") {
                            Button { viewingScan = true } label: {
                                Image(uiImage: scanImage)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxHeight: 220)
                                    .clipShape(.rect(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("View scanned bill")
                        }
                    }
                }
                .padding(16)
            }
            .background(Theme.background)
            .navigationTitle(instance.bill?.name ?? String(localized: "Payment"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .fullScreenCover(isPresented: $viewingScan) {
                if let scanImage { ImageViewer(image: scanImage, title: String(localized: "Scanned bill")) }
            }
        }
        .onAppear { receiptData = payment?.receiptData }
        // Saved as soon as it's picked or removed, so there's nothing to confirm.
        .onChange(of: receiptData) { _, data in
            payment?.receiptData = data
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            FieldLabel(label)
            Spacer()
            Text(value)
                .font(.outfit(16, weight: .semibold))
                .foregroundStyle(Theme.ink)
                .multilineTextAlignment(.trailing)
        }
    }
}
