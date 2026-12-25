import Testing

@testable import DiarchyCore

private func transfer(
    _ name: String = "Report.pdf", items: Int = 1, toHost: Bool = true, done: UInt64 = 0, total: UInt64? = 100
) -> FilesStatus.Transfer {
    FilesStatus.Transfer(id: 7, name: name, items: items, toHost: toHost, done: done, total: total)
}

@Suite struct TransferPresentationTests {
    @Test(arguments: [
        (transfer(done: 40), "Report.pdf", "To the host, 40 %"),
        (transfer(items: 3, done: 40), "Report.pdf and 2 more", "To the host, 40 %"),
        (transfer(items: 2, toHost: false), "Report.pdf and 1 more", "To this Mac, 0 %"),
        (transfer(total: nil), "Report.pdf", "To the host, counting…"),
        // Only a transfer that is complete says 100.
        (transfer(done: 999_999, total: 1_000_000), "Report.pdf", "To the host, 99 %"),
        (transfer(done: 1_000_000, total: 1_000_000), "Report.pdf", "To the host, 100 %"),
        // Empty files and folders have nothing to count, and a file can grow while it is read.
        (transfer(total: 0), "Report.pdf", "To the host, 100 %"),
        (transfer(done: 150), "Report.pdf", "To the host, 100 %"),
        (transfer(done: .max / 2, total: .max), "Report.pdf", "To the host, 50 %"),
    ])
    func saysWhatIsOnItsWayAndHowFar(transfer: FilesStatus.Transfer, title: String, detail: String) {
        let row = TransferPresentation(transfer)
        #expect(row.title == title)
        #expect(row.detail == detail)
    }

    @Test func theStopButtonNamesWhatItStops() {
        #expect(TransferPresentation(transfer(items: 3)).stopLabel == "Stop sending Report.pdf and 2 more to the host")
        #expect(TransferPresentation(transfer(toHost: false)).stopLabel == "Stop sending Report.pdf to this Mac")
    }
}
