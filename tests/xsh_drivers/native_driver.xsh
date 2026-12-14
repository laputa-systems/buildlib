use readiness

let judged = readiness.native_result(bytes.from_text(args[0]), args[1], args[2])?
print (json.encode({value: [judged.ready, judged.report]})?)
