-- The help file is the manual that :help shows after install. lazy.nvim runs
-- :helptags on doc/, and a duplicate tag makes that fail, so :help finds no
-- page. A link to a tag that does not exist sends the reader nowhere. This
-- spec builds the tags as lazy.nvim does and checks every link.
local TESTS_DIR = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h:h')
local REPO_DIR = vim.fn.fnamemodify(TESTS_DIR, ':h')
local HELP_FILE = 'vscode-compat.txt'
-- The 'textwidth' of the modeline. A longer line wraps in a narrow window.
local MAX_WIDTH = 78
-- The tags that the README and the startup notices send the user to.
local REQUIRED_TAGS = {
  'vscode-compat',
  'vscode-compat-install',
  ':VscodeValidate',
  'vscode-compat-conflict',
  'vscode-compat-limits',
}

local doc_dir = vim.fn.tempname()
vim.fn.mkdir(doc_dir, 'p')
assert(
  vim.uv.fs_copyfile(
    vim.fs.joinpath(REPO_DIR, 'doc', HELP_FILE),
    vim.fs.joinpath(doc_dir, HELP_FILE)
  )
)
-- :helptags raises E154 on a duplicate tag.
vim.cmd.helptags(vim.fn.fnameescape(doc_dir))

---@param tags_file string
---@param known table<string, boolean>
local function add_tags(tags_file, known)
  for _, line in ipairs(vim.fn.readfile(tags_file)) do
    known[line:match('^[^\t]+')] = true
  end
end

local own_tags = {}
add_tags(vim.fs.joinpath(doc_dir, 'tags'), own_tags)
vim.fn.delete(doc_dir, 'rf')

for _, tag in ipairs(REQUIRED_TAGS) do
  assert(own_tags[tag], ('the help file has no tag *%s*'):format(tag))
end

-- A link can also point to a tag of the Neovim manual, such as |:trust|.
local known_tags = vim.deepcopy(own_tags)
add_tags(vim.fs.joinpath(vim.env.VIMRUNTIME, 'doc', 'tags'), known_tags)

local lines = vim.fn.readfile(vim.fs.joinpath(REPO_DIR, 'doc', HELP_FILE))
local problems = {}
-- A code block starts with a line that ends in '>' or '>lang' and ends
-- at a line that starts with '<'. Its '|' is Lua code, not a link.
local in_code = false
for number, line in ipairs(lines) do
  if vim.fn.strdisplaywidth(line) > MAX_WIDTH then
    table.insert(problems, ('line %d is wider than %d'):format(number, MAX_WIDTH))
  end

  if in_code and line:match('^<') then
    in_code = false
  end
  if not in_code then
    for link in line:gmatch('|([^|%s]+)|') do
      if not known_tags[link] then
        table.insert(problems, ('line %d links to |%s|, which is no tag'):format(number, link))
      end
    end
  end
  if line:match('>%a*$') then
    in_code = true
  end
end

assert(#problems == 0, table.concat(problems, '\n'))
