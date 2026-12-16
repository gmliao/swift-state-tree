// MUST NOT compile: the token copied out of a borrowed step.
final class Box { var kept: FlowAnswerToken? = nil }
func peek(_ step: borrowing Step, _ box: Box) { box.kept = step.answer }
