# borrows

Views whose place changes only where no later read needs them, around loops: a view read in a loop, its place changed after the loop; a view bound in each pass and its place changed after its read in that pass, which the next pass binds anew; and a change in a loop followed by `break`, so no pass reads the view after it. Each body is accepted, and its checked row compared.
