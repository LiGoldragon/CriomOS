[
  .elements[]
  | select(any(.storePaths[]?; (split("/")[-1][33:]) == $name))
]
| length == 1 and .[0].active == true and .[0].storePaths == [$wanted]
