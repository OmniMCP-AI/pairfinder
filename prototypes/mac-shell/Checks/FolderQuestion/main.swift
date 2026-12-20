import Foundation
import PaneNavigation

var calendar = Calendar(identifier: .gregorian)
calendar.timeZone = TimeZone(secondsFromGMT: 0)!
let reference = calendar.date(from: DateComponents(year: 2027, month: 1, day: 8))!
let expected = DateInterval(start: calendar.date(from: DateComponents(year: 2026, month: 12, day: 1))!,
                            end: calendar.date(from: DateComponents(year: 2027, month: 1, day: 1))!)
let root = Data("/sample folder".utf8)
let invoices = FolderQuestion(text: "Find last month’s invoices", now: reference, calendar: calendar)
precondition(invoices == .invoices(expected))
precondition(invoices?.arguments(root: root, selectedName: nil)?.dropFirst(2).first == Data("invoice".utf8))
let find = FolderQuestion(text: "Find files named Quarterly Report.pdf")
precondition(find?.arguments(root: root, selectedName: nil)?.last == Data("Quarterly Report.pdf".utf8))
let explain = FolderQuestion(text: "Why is this file so large?")
let name = Data([255, 32, 97])
precondition(explain?.arguments(root: root, selectedName: nil) == nil)
precondition(explain?.arguments(root: root, selectedName: name)?.last == name)
precondition(FolderQuestion(text: "Help me organize this folder") == .organize)
precondition(FolderQuestion(text: "Find and delete last month's invoices") == nil)
precondition(FolderQuestion(text: "Show invoices from last month and upload them") == nil)
print("Folder question intent checks passed")
