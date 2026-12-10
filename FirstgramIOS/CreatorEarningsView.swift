import SwiftUI

struct CreatorEarningsView: View {
    @ObservedObject var store: SocialStore
    @State private var overview: CreatorEarningsOverview?
    @State private var holderName = ""
    @State private var bankCode = ""
    @State private var accountNumber = ""
    @State private var isLoading = false
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        List {
            Section {
                if let overview {
                    LabeledContent("earnings.total", value: "\(overview.totalEarnedTWD)")
                    LabeledContent("earnings.available", value: "\(overview.availableTWD)")
                } else if isLoading {
                    ProgressView()
                }
            }

            Section {
                TextField("earnings.account_holder", text: $holderName)
                    .textContentType(.name)
                TextField("earnings.bank_code", text: $bankCode)
                    .keyboardType(.numberPad)
                TextField("earnings.account_number", text: $accountNumber)
                    .keyboardType(.numberPad)
                Button("earnings.save_account") { Task { await saveAccount() } }
                    .disabled(busy || !accountFormValid)
            }

            if let overview, overview.hasAccount {
                Section {
                    Button("earnings.request_payout") { Task { await requestPayout() } }
                        .disabled(busy || overview.availableTWD <= 0)
                }
            }

            Section {
                Text("earnings.terms")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if let message {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("earnings.title")
        .task { await reload() }
    }

    private var accountFormValid: Bool {
        let holder = holderName.trimmingCharacters(in: .whitespaces)
        return (1...100).contains(holder.count)
            && bankCode.range(of: "^[0-9]{3,7}$", options: .regularExpression) != nil
            && accountNumber.range(of: "^[0-9]{6,20}$", options: .regularExpression) != nil
    }

    private func reload() async {
        isLoading = true
        defer { isLoading = false }
        overview = try? await store.creatorEarnings()
        if let overview {
            if holderName.isEmpty { holderName = overview.accountHolderName ?? "" }
            if bankCode.isEmpty { bankCode = overview.bankCode ?? "" }
            if accountNumber.isEmpty { accountNumber = overview.accountNumber ?? "" }
        }
    }

    private func saveAccount() async {
        busy = true
        defer { busy = false }
        do {
            try await store.saveCreatorPayoutAccount(
                CreatorPayoutAccountInput(
                    accountHolderName: holderName.trimmingCharacters(in: .whitespaces),
                    bankCode: bankCode,
                    accountNumber: accountNumber
                )
            )
            await reload()
        } catch {
            // No approved copy for this failure path; leave the form unchanged.
        }
    }

    private func requestPayout() async {
        guard let available = overview?.availableTWD, available > 0 else { return }
        busy = true
        defer { busy = false }
        do {
            _ = try await store.requestCreatorPayout(amountTWD: available)
            message = String(localized: "earnings.payout_submitted")
            await reload()
        } catch {
            message = String(localized: "earnings.payout_below_fee")
        }
    }
}
