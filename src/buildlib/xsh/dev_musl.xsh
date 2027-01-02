##! Assemble a deterministic compiler root from the pinned, locally cached SDK closure.

use hashing
use locks
use oci_layout
use safe_extract
use sdk
use targets

## The requested output directory was already occupied before staging.
export error ExportError = DestinationExists

## Input roles in the pinned compiler and optional Boxes closures.
export enum Role: Str { Sdk = "sdk", Loader = "loader", Llvm = "llvm", Xsh = "xsh", Core = "core", Epsh = "epsh", Git = "git", Jaq = "jaq", Certificates = "certificates" }
## A selected input's immutable identity, independent of its host location.
export type Input = {role: Role, name: Str, version: Str, size: Int, sha256: Str}
## The archive identity and selected inputs of a compiler root.
export type Manifest = {schema: Int, target: Str, inputs: List[Input], archive: Archive, oci: oci_layout.Image?}
## The exported tar's content identity.
export type Archive = {name: Str, size: Int, sha256: Str}

proc identity(item: locks.Input, role: Role) -> Result[Input, Error] {
  guard let size = item.size else { fail f"missing size for {role}" }
  Ok(Input(role:, name: item.name, version: item.version, size:, sha256: item.sha256))
}

# safe_extract materializes directory modes under the host umask and parent setgid.
# The exported root uses accessible, stable directory modes regardless of either.
proc normalize_directories(root: Path) -> Result[Unit, Error] {
  root.chmod(0o755)?
  for entry in fs.walk(root, gitignore: false, hidden: true)? {
    if entry.kind == "dir" { entry.path.chmod(0o755)? }
  }
  Ok()
}

const XSH_REV = "086ec50a9bb82feea909bd6fce8f08732afc6029"
const EPSH_REV = "9f6765f838be9fa63bd9e9ea03f1179a51badc70"
const GIT_REV = "1b8bfcc292d62f7238572bd54a50c4ae178d6b14"
const JAQ_REV = "477b0407d558e61531336f9ac5040d200cf5d728"
const CERTIFICATES_DATE = "2026-10-20"
const CORE_SHA = "a9e9d369749a470a51a743e4c4ea77e61af58e293940a9af56df7059ad0983cf"

# Git COPYING from the pinned upstream git-2.98.0 source archive (sha256
# e47d8a27b093a7f1c3bb7dd0b11af9a9f187b14b62349033f45e7e3c7ad15725).
# Jaq LICENSE-MIT from the pinned source revision. The release binaries omit both.
const GIT_LICENSE = "\n Note that the only valid version of the GPL as far as this project\n is concerned is _this_ particular version of the license (ie v2, not\n v2.2 or v3.x or whatever), unless explicitly otherwise stated.\n\n HOWEVER, in order to allow a migration to GPLv3 if that seems like\n a good idea, I also ask that people involved with the project make\n their preferences known. In particular, if you trust me to make that\n decision, you might note so in your copyright message, ie something\n like\n\n\tThis file is licensed under the GPL v2, or a later version\n\tat the discretion of Linus.\n\n  might avoid issues. But we can also just decide to synchronize and\n  contact all copyright holders on record if/when the occasion arises.\n\n\t\t\tLinus Torvalds\n\n----------------------------------------\n\n\t\t    GNU GENERAL PUBLIC LICENSE\n\t\t       Version 2, June 1991\n\n Copyright (C) 1989, 1991 Free Software Foundation, Inc.,\n 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA\n Everyone is permitted to copy and distribute verbatim copies\n of this license document, but changing it is not allowed.\n\n\t\t\t    Preamble\n\n  The licenses for most software are designed to take away your\nfreedom to share and change it.  By contrast, the GNU General Public\nLicense is intended to guarantee your freedom to share and change free\nsoftware--to make sure the software is free for all its users.  This\nGeneral Public License applies to most of the Free Software\nFoundation's software and to any other program whose authors commit to\nusing it.  (Some other Free Software Foundation software is covered by\nthe GNU Lesser General Public License instead.)  You can apply it to\nyour programs, too.\n\n  When we speak of free software, we are referring to freedom, not\nprice.  Our General Public Licenses are designed to make sure that you\nhave the freedom to distribute copies of free software (and charge for\nthis service if you wish), that you receive source code or can get it\nif you want it, that you can change the software or use pieces of it\nin new free programs; and that you know you can do these things.\n\n  To protect your rights, we need to make restrictions that forbid\nanyone to deny you these rights or to ask you to surrender the rights.\nThese restrictions translate to certain responsibilities for you if you\ndistribute copies of the software, or if you modify it.\n\n  For example, if you distribute copies of such a program, whether\ngratis or for a fee, you must give the recipients all the rights that\nyou have.  You must make sure that they, too, receive or can get the\nsource code.  And you must show them these terms so they know their\nrights.\n\n  We protect your rights with two steps: (1) copyright the software, and\n(2) offer you this license which gives you legal permission to copy,\ndistribute and/or modify the software.\n\n  Also, for each author's protection and ours, we want to make certain\nthat everyone understands that there is no warranty for this free\nsoftware.  If the software is modified by someone else and passed on, we\nwant its recipients to know that what they have is not the original, so\nthat any problems introduced by others will not reflect on the original\nauthors' reputations.\n\n  Finally, any free program is threatened constantly by software\npatents.  We wish to avoid the danger that redistributors of a free\nprogram will individually obtain patent licenses, in effect making the\nprogram proprietary.  To prevent this, we have made it clear that any\npatent must be licensed for everyone's free use or not licensed at all.\n\n  The precise terms and conditions for copying, distribution and\nmodification follow.\n\n\t\t    GNU GENERAL PUBLIC LICENSE\n   TERMS AND CONDITIONS FOR COPYING, DISTRIBUTION AND MODIFICATION\n\n  0. This License applies to any program or other work which contains\na notice placed by the copyright holder saying it may be distributed\nunder the terms of this General Public License.  The \"Program\", below,\nrefers to any such program or work, and a \"work based on the Program\"\nmeans either the Program or any derivative work under copyright law:\nthat is to say, a work containing the Program or a portion of it,\neither verbatim or with modifications and/or translated into another\nlanguage.  (Hereinafter, translation is included without limitation in\nthe term \"modification\".)  Each licensee is addressed as \"you\".\n\nActivities other than copying, distribution and modification are not\ncovered by this License; they are outside its scope.  The act of\nrunning the Program is not restricted, and the output from the Program\nis covered only if its contents constitute a work based on the\nProgram (independent of having been made by running the Program).\nWhether that is true depends on what the Program does.\n\n  1. You may copy and distribute verbatim copies of the Program's\nsource code as you receive it, in any medium, provided that you\nconspicuously and appropriately publish on each copy an appropriate\ncopyright notice and disclaimer of warranty; keep intact all the\nnotices that refer to this License and to the absence of any warranty;\nand give any other recipients of the Program a copy of this License\nalong with the Program.\n\nYou may charge a fee for the physical act of transferring a copy, and\nyou may at your option offer warranty protection in exchange for a fee.\n\n  2. You may modify your copy or copies of the Program or any portion\nof it, thus forming a work based on the Program, and copy and\ndistribute such modifications or work under the terms of Section 1\nabove, provided that you also meet all of these conditions:\n\n    a) You must cause the modified files to carry prominent notices\n    stating that you changed the files and the date of any change.\n\n    b) You must cause any work that you distribute or publish, that in\n    whole or in part contains or is derived from the Program or any\n    part thereof, to be licensed as a whole at no charge to all third\n    parties under the terms of this License.\n\n    c) If the modified program normally reads commands interactively\n    when run, you must cause it, when started running for such\n    interactive use in the most ordinary way, to print or display an\n    announcement including an appropriate copyright notice and a\n    notice that there is no warranty (or else, saying that you provide\n    a warranty) and that users may redistribute the program under\n    these conditions, and telling the user how to view a copy of this\n    License.  (Exception: if the Program itself is interactive but\n    does not normally print such an announcement, your work based on\n    the Program is not required to print an announcement.)\n\nThese requirements apply to the modified work as a whole.  If\nidentifiable sections of that work are not derived from the Program,\nand can be reasonably considered independent and separate works in\nthemselves, then this License, and its terms, do not apply to those\nsections when you distribute them as separate works.  But when you\ndistribute the same sections as part of a whole which is a work based\non the Program, the distribution of the whole must be on the terms of\nthis License, whose permissions for other licensees extend to the\nentire whole, and thus to each and every part regardless of who wrote it.\n\nThus, it is not the intent of this section to claim rights or contest\nyour rights to work written entirely by you; rather, the intent is to\nexercise the right to control the distribution of derivative or\ncollective works based on the Program.\n\nIn addition, mere aggregation of another work not based on the Program\nwith the Program (or with a work based on the Program) on a volume of\na storage or distribution medium does not bring the other work under\nthe scope of this License.\n\n  3. You may copy and distribute the Program (or a work based on it,\nunder Section 2) in object code or executable form under the terms of\nSections 1 and 2 above provided that you also do one of the following:\n\n    a) Accompany it with the complete corresponding machine-readable\n    source code, which must be distributed under the terms of Sections\n    1 and 2 above on a medium customarily used for software interchange; or,\n\n    b) Accompany it with a written offer, valid for at least three\n    years, to give any third party, for a charge no more than your\n    cost of physically performing source distribution, a complete\n    machine-readable copy of the corresponding source code, to be\n    distributed under the terms of Sections 1 and 2 above on a medium\n    customarily used for software interchange; or,\n\n    c) Accompany it with the information you received as to the offer\n    to distribute corresponding source code.  (This alternative is\n    allowed only for noncommercial distribution and only if you\n    received the program in object code or executable form with such\n    an offer, in accord with Subsection b above.)\n\nThe source code for a work means the preferred form of the work for\nmaking modifications to it.  For an executable work, complete source\ncode means all the source code for all modules it contains, plus any\nassociated interface definition files, plus the scripts used to\ncontrol compilation and installation of the executable.  However, as a\nspecial exception, the source code distributed need not include\nanything that is normally distributed (in either source or binary\nform) with the major components (compiler, kernel, and so on) of the\noperating system on which the executable runs, unless that component\nitself accompanies the executable.\n\nIf distribution of executable or object code is made by offering\naccess to copy from a designated place, then offering equivalent\naccess to copy the source code from the same place counts as\ndistribution of the source code, even though third parties are not\ncompelled to copy the source along with the object code.\n\n  4. You may not copy, modify, sublicense, or distribute the Program\nexcept as expressly provided under this License.  Any attempt\notherwise to copy, modify, sublicense or distribute the Program is\nvoid, and will automatically terminate your rights under this License.\nHowever, parties who have received copies, or rights, from you under\nthis License will not have their licenses terminated so long as such\nparties remain in full compliance.\n\n  5. You are not required to accept this License, since you have not\nsigned it.  However, nothing else grants you permission to modify or\ndistribute the Program or its derivative works.  These actions are\nprohibited by law if you do not accept this License.  Therefore, by\nmodifying or distributing the Program (or any work based on the\nProgram), you indicate your acceptance of this License to do so, and\nall its terms and conditions for copying, distributing or modifying\nthe Program or works based on it.\n\n  6. Each time you redistribute the Program (or any work based on the\nProgram), the recipient automatically receives a license from the\noriginal licensor to copy, distribute or modify the Program subject to\nthese terms and conditions.  You may not impose any further\nrestrictions on the recipients' exercise of the rights granted herein.\nYou are not responsible for enforcing compliance by third parties to\nthis License.\n\n  7. If, as a consequence of a court judgment or allegation of patent\ninfringement or for any other reason (not limited to patent issues),\nconditions are imposed on you (whether by court order, agreement or\notherwise) that contradict the conditions of this License, they do not\nexcuse you from the conditions of this License.  If you cannot\ndistribute so as to satisfy simultaneously your obligations under this\nLicense and any other pertinent obligations, then as a consequence you\nmay not distribute the Program at all.  For example, if a patent\nlicense would not permit royalty-free redistribution of the Program by\nall those who receive copies directly or indirectly through you, then\nthe only way you could satisfy both it and this License would be to\nrefrain entirely from distribution of the Program.\n\nIf any portion of this section is held invalid or unenforceable under\nany particular circumstance, the balance of the section is intended to\napply and the section as a whole is intended to apply in other\ncircumstances.\n\nIt is not the purpose of this section to induce you to infringe any\npatents or other property right claims or to contest validity of any\nsuch claims; this section has the sole purpose of protecting the\nintegrity of the free software distribution system, which is\nimplemented by public license practices.  Many people have made\ngenerous contributions to the wide range of software distributed\nthrough that system in reliance on consistent application of that\nsystem; it is up to the author/donor to decide if he or she is willing\nto distribute software through any other system and a licensee cannot\nimpose that choice.\n\nThis section is intended to make thoroughly clear what is believed to\nbe a consequence of the rest of this License.\n\n  8. If the distribution and/or use of the Program is restricted in\ncertain countries either by patents or by copyrighted interfaces, the\noriginal copyright holder who places the Program under this License\nmay add an explicit geographical distribution limitation excluding\nthose countries, so that distribution is permitted only in or among\ncountries not thus excluded.  In such case, this License incorporates\nthe limitation as if written in the body of this License.\n\n  9. The Free Software Foundation may publish revised and/or new versions\nof the General Public License from time to time.  Such new versions will\nbe similar in spirit to the present version, but may differ in detail to\naddress new problems or concerns.\n\nEach version is given a distinguishing version number.  If the Program\nspecifies a version number of this License which applies to it and \"any\nlater version\", you have the option of following the terms and conditions\neither of that version or of any later version published by the Free\nSoftware Foundation.  If the Program does not specify a version number of\nthis License, you may choose any version ever published by the Free Software\nFoundation.\n\n  10. If you wish to incorporate parts of the Program into other free\nprograms whose distribution conditions are different, write to the author\nto ask for permission.  For software which is copyrighted by the Free\nSoftware Foundation, write to the Free Software Foundation; we sometimes\nmake exceptions for this.  Our decision will be guided by the two goals\nof preserving the free status of all derivatives of our free software and\nof promoting the sharing and reuse of software generally.\n\n\t\t\t    NO WARRANTY\n\n  11. BECAUSE THE PROGRAM IS LICENSED FREE OF CHARGE, THERE IS NO WARRANTY\nFOR THE PROGRAM, TO THE EXTENT PERMITTED BY APPLICABLE LAW.  EXCEPT WHEN\nOTHERWISE STATED IN WRITING THE COPYRIGHT HOLDERS AND/OR OTHER PARTIES\nPROVIDE THE PROGRAM \"AS IS\" WITHOUT WARRANTY OF ANY KIND, EITHER EXPRESSED\nOR IMPLIED, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF\nMERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE.  THE ENTIRE RISK AS\nTO THE QUALITY AND PERFORMANCE OF THE PROGRAM IS WITH YOU.  SHOULD THE\nPROGRAM PROVE DEFECTIVE, YOU ASSUME THE COST OF ALL NECESSARY SERVICING,\nREPAIR OR CORRECTION.\n\n  12. IN NO EVENT UNLESS REQUIRED BY APPLICABLE LAW OR AGREED TO IN WRITING\nWILL ANY COPYRIGHT HOLDER, OR ANY OTHER PARTY WHO MAY MODIFY AND/OR\nREDISTRIBUTE THE PROGRAM AS PERMITTED ABOVE, BE LIABLE TO YOU FOR DAMAGES,\nINCLUDING ANY GENERAL, SPECIAL, INCIDENTAL OR CONSEQUENTIAL DAMAGES ARISING\nOUT OF THE USE OR INABILITY TO USE THE PROGRAM (INCLUDING BUT NOT LIMITED\nTO LOSS OF DATA OR DATA BEING RENDERED INACCURATE OR LOSSES SUSTAINED BY\nYOU OR THIRD PARTIES OR A FAILURE OF THE PROGRAM TO OPERATE WITH ANY OTHER\nPROGRAMS), EVEN IF SUCH HOLDER OR OTHER PARTY HAS BEEN ADVISED OF THE\nPOSSIBILITY OF SUCH DAMAGES.\n\n\t\t     END OF TERMS AND CONDITIONS\n\n\t    How to Apply These Terms to Your New Programs\n\n  If you develop a new program, and you want it to be of the greatest\npossible use to the public, the best way to achieve this is to make it\nfree software which everyone can redistribute and change under these terms.\n\n  To do so, attach the following notices to the program.  It is safest\nto attach them to the start of each source file to most effectively\nconvey the exclusion of warranty; and each file should have at least\nthe \"copyright\" line and a pointer to where the full notice is found.\n\n    <one line to give the program's name and a brief idea of what it does.>\n    Copyright (C) <year>  <name of author>\n\n    This program is free software; you can redistribute it and/or modify\n    it under the terms of the GNU General Public License as published by\n    the Free Software Foundation; either version 2 of the License, or\n    (at your option) any later version.\n\n    This program is distributed in the hope that it will be useful,\n    but WITHOUT ANY WARRANTY; without even the implied warranty of\n    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the\n    GNU General Public License for more details.\n\n    You should have received a copy of the GNU General Public License along\n    with this program; if not, write to the Free Software Foundation, Inc.,\n    51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.\n\nAlso add information on how to contact you by electronic and paper mail.\n\nIf the program is interactive, make it output a short notice like this\nwhen it starts in an interactive mode:\n\n    Gnomovision version 69, Copyright (C) year name of author\n    Gnomovision comes with ABSOLUTELY NO WARRANTY; for details type `show w'.\n    This is free software, and you are welcome to redistribute it\n    under certain conditions; type `show c' for details.\n\nThe hypothetical commands `show w' and `show c' should show the appropriate\nparts of the General Public License.  Of course, the commands you use may\nbe called something other than `show w' and `show c'; they could even be\nmouse-clicks or menu items--whatever suits your program.\n\nYou should also get your employer (if you work as a programmer) or your\nschool, if any, to sign a \"copyright disclaimer\" for the program, if\nnecessary.  Here is a sample; alter the names:\n\n  Yoyodyne, Inc., hereby disclaims all copyright interest in the program\n  `Gnomovision' (which makes passes at compilers) written by James Hacker.\n\n  <signature of Ty Coon>, 1 April 1989\n  Ty Coon, President of Vice\n\nThis General Public License does not permit incorporating your program into\nproprietary programs.  If your program is a subroutine library, you may\nconsider it more useful to permit linking proprietary applications with the\nlibrary.  If this is what you want to do, use the GNU Lesser General\nPublic License instead of this License.\n"
const JAQ_LICENSE = "Permission is hereby granted, free of charge, to any\nperson obtaining a copy of this software and associated\ndocumentation files (the \"Software\"), to deal in the\nSoftware without restriction, including without\nlimitation the rights to use, copy, modify, merge,\npublish, distribute, sublicense, and/or sell copies of\nthe Software, and to permit persons to whom the Software\nis furnished to do so, subject to the following\nconditions:\n\nThe above copyright notice and this permission notice\nshall be included in all copies or substantial portions\nof the Software.\n\nTHE SOFTWARE IS PROVIDED \"AS IS\", WITHOUT WARRANTY OF\nANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED\nTO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A\nPARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT\nSHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY\nCLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION\nOF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR\nIN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER\nDEALINGS IN THE SOFTWARE.\n"

type ToolPin = {role: Role, name: Str, version: Str, sha256: Str, url: Str}

proc tool_pins(host: targets.Target) -> Result[List[ToolPin], Error] {
  let xsh_sha = if host.machine == "x86_64" {
    "48b8ee26fcab0f6f5afb293bedd25045fc2d0b111cecea7442b853936e3cc409"
  } else if host.machine == "aarch64" {
    "9663099075baf6f714357b7a0291f3ccda734de3589f32223ed29fd02a8c10b1"
  } else { fail f"no Boxes tools for {host.triple}" }
  let epsh_sha = if host.machine == "x86_64" {
    "12fc56af2c64b5f06e803bc15e2fb3904be211bb40b3d39c2df0f07bdff9d097"
  } else { "5de6faf648129bacd3518ac8eae52da99d8d0399cfe9df58e9672f8d66e46dda" }
  let git_sha = if host.machine == "x86_64" {
    "116bded40bb65d8cec8ea7fd8480b44a2529155824e1b5205c7a306996359458"
  } else { "872d0065d241937cf7c0e27fe8111620d1d95f902d8a1d33d268dfb007ab9a93" }
  let jaq_sha = if host.machine == "x86_64" {
    "47ab25725dd0dc99643bd3151b88fed7105a1ff45da247619f6debde17bd6765"
  } else { "27e723b7c95775511070d9e9c88206ed1b3fbec8ef1bc35d7b083d357b1a28ed" }
  Ok([
    ToolPin(role: .Xsh, name: f"xsh-release-{XSH_REV}-{host.triple}.tar.xz", version: XSH_REV, sha256: xsh_sha,
      url: f"https://github.com/laputa-systems/xsh/releases/download/release-{XSH_REV}/xsh-release-{XSH_REV}-{host.triple}.tar.xz"),
    ToolPin(role: .Core, name: f"core-release-{XSH_REV}.tar.xz", version: XSH_REV, sha256: CORE_SHA,
      url: f"https://github.com/laputa-systems/xsh/releases/download/release-{XSH_REV}/core-release-{XSH_REV}.tar.xz"),
    ToolPin(role: .Epsh, name: f"epsh-{host.triple}-static.tar.xz", version: EPSH_REV, sha256: epsh_sha,
      url: f"https://github.com/joshuarli/ish/releases/download/release-{EPSH_REV}/epsh-{host.triple}-static.tar.xz"),
    ToolPin(role: .Git, name: f"git-2.98.0-{host.triple}.tar.xz", version: GIT_REV, sha256: git_sha,
      url: f"https://github.com/laputa-systems/git-build/releases/download/release-{GIT_REV}/git-2.98.0-{host.triple}.tar.xz"),
    ToolPin(role: .Jaq, name: f"jaq-{host.triple}.tar.xz", version: JAQ_REV, sha256: jaq_sha,
      url: f"https://github.com/laputa-systems/jaq/releases/download/release-{JAQ_REV}/jaq-{host.triple}.tar.xz"),
    ToolPin(role: .Certificates, name: f"cacert-{CERTIFICATES_DATE}.pem", version: CERTIFICATES_DATE,
      sha256: "796f1389bfea13c0ed78f663b765baaff54a508e5483786bd6ece73c5e3e3cbe", url: f"https://curl.se/ca/cacert-{CERTIFICATES_DATE}.pem"),
  ])
}

## Populate the SDK and Boxes caches with their verified native inputs.
export proc acquire(cache: Path, boxes: Path) -> Result[Unit, Error] {
  let _ = sdk.acquire(cache)?
  for pin in tool_pins(targets.native_target()?)? {
    let item = locks.Input(name: pin.name, version: pin.version, sha256: pin.sha256, urls: [pin.url],
      size: null, role: null, target: null, license: null, purpose: null, extra: {})
    let _ = locks.fetch_input_with(item, boxes / pin.name, locks.download, unsized: 100000000)?
  }
  Ok()
}

# Copy first and authenticate the exact bytes that extraction will consume.
proc tool_snapshot(source: Path, pin: ToolPin, staging: Path) -> Result[Input, Error] {
  let info = fs.stat(source)?
  guard info.kind == "file" and info.size > 0 and info.size <= 100000000 else { fail f"invalid tool archive {source}" }
  let copy = staging / pin.name
  let _ = fs.copy_file(source, copy, overwrite: false)?
  let copied = fs.stat(copy, follow_symlinks: false)?
  guard copied.kind == "file" and copied.size == info.size and hashing.sha256_file(copy)? == pin.sha256 else {
    fail f"tool archive mismatch: {source}"
  }
  Ok(Input(role: pin.role, name: pin.name, version: pin.version, size: copied.size, sha256: pin.sha256))
}

proc reject_extra_archives(directory: Path, names: List[Str]) -> Result[Unit, Error] {
  for entry in fs.children(directory)? {
    let archive = [suffix for suffix in [".tar", ".tar.xz", ".tar.gz", ".tar.bz2", ".tar.zst", ".tgz", ".zip"] if entry.name.ends_with(suffix)]
    if !archive.is_empty() and !(entry.name in names) { fail f"unexpected archive {entry.name}" }
  }
  Ok()
}

# GCC's start files call these two, and LLVM's unwinder does not define them. It reads the
# frames that the loader lists, so there is nothing to record.
const FRAME_REGISTRATION = """void __register_frame_info(const void *frames, void *object) { (void)frames; (void)object; }
void *__deregister_frame_info(const void *frames) { (void)frames; return 0; }
"""

# Rust's musl toolchains load GCC's runtime library. Link one from LLVM's unwinder and builtins.
proc add_gcc_runtime(root: Path, scratch: Path, host: targets.Target) -> Result[Unit, Error] {
  let loader = root / "lib" / f"ld-musl-{host.machine}.so.1"
  let llvm = root / "opt/laputa/llvm"
  let runtime = llvm / "lib/musl"
  let work = scratch / "gcc-runtime"
  work.mkdir()?
  let source = work / "frame.c"
  source.write(FRAME_REGISTRATION)?
  # The runtime directory's own libc.so names the loader under /lib, which the build host need not have.
  (work / "libc.so").symlink(to: path.absolute(loader)?)?
  let library = work / "libgcc_s.so.1"
  let builtins = llvm / f"lib/clang/23/lib/linux/libclang_rt.builtins-{host.machine}.a"
  let steps = [
    ["clang-23", "--no-default-config", f"--target={host.machine}-linux-musl", "-nostdinc", "-O2", "-fPIC", "-c", source.display(), "-o", f"{work}/frame.o"],
    # The archive hides its functions, and a shared library exports only visible ones.
    ["llvm-objcopy", "--wildcard", "--set-symbol-visibility=*=default", builtins.display(), f"{work}/builtins.a"],
    ["ld.lld", "-shared", "-Bsymbolic", "--eh-frame-hdr", "--strip-all", "--build-id=none", "-z", "defs", "-z", "relro", "-z", "now",
      "-soname", "libgcc_s.so.1", "-o", library.display(), "--whole-archive", f"{llvm}/lib/libunwind.a", f"{work}/builtins.a", "--no-whole-archive",
      f"{work}/frame.o", "-L", work.display(), "-L", runtime.display(), "-lc"],
  ]
  for step in steps {
    let result = sdk.capture_musl(loader, llvm / "bin" / step[0], [runtime], step[1..], {LC_ALL: "C"})?
    guard result.status.ok else { fail f"{step[0]} failed on the GCC runtime: {result.stderr.utf8()?}" }
  }
  library.chmod(0o755)?
  fs.rename_noreplace(library, runtime / "libgcc_s.so.1")?
  (runtime / "libgcc_s.so").symlink(to: p"libgcc_s.so.1")?
  (root / "usr/lib/libgcc_s.so.1").symlink(to: p"../../opt/laputa/llvm/lib/musl/libgcc_s.so.1")?
}

proc add_boxes(root: Path, scratch: Path, tools: Path, host: targets.Target) -> Result[List[Input], Error] {
  let pins = tool_pins(host)?
  reject_extra_archives(tools, [pin.name for pin in pins])?
  let snapshots = scratch / "tool-archives"
  snapshots.mkdir()?
  var inputs: List[Input] = []
  for pin in pins { inputs += [tool_snapshot(tools / pin.name, pin, snapshots)?] }
  let extracted = scratch / "tools"
  extracted.mkdir()?
  for pin in pins {
    continue when pin.role == .Certificates
    safe_extract.extract(snapshots / pin.name, extracted / f"{pin.role}")?
  }
  let bin = root / "usr/bin"
  bin.mkdir()?
  let git = extracted / "git"
  for entry in fs.children(git / "bin")? { fs.rename_noreplace(entry.path, bin / entry.name)? }
  fs.rename_noreplace(git / "libexec", root / "usr/libexec")?
  fs.rename_noreplace(git / "share", root / "usr/share")?
  let jaq = extracted / "jaq" / f"jaq-{host.triple}"
  guard fs.stat(bin / "git", follow_symlinks: false)?.kind == "file" and fs.stat(jaq, follow_symlinks: false)?.kind == "file" else {
    fail "Git and jaq executables must be regular files"
  }
  fs.rename_noreplace(jaq, bin / "jaq")?
  for name in ["git", "jaq"] {
    let notice = root / "usr/share/licenses" / name
    notice.mkdir()?
    let text = if name == "git" { GIT_LICENSE } else { JAQ_LICENSE }
    (notice / "LICENSE").write(text, mode: 0o644)?
  }
  let llvm_bin = root / "opt/laputa/llvm/bin"
  guard fs.stat(llvm_bin, follow_symlinks: false)?.kind == "dir" else { fail "LLVM bin must be a directory" }
  let compiler = fs.stat(llvm_bin / "clang-23", follow_symlinks: false)?
  guard compiler.kind == "file" and compiler.size > 0 and compiler.mode.bit_and(0o111) != 0 else {
    fail "LLVM clang-23 must be a nonempty executable regular file"
  }
  let destination = llvm_bin / "clang.cfg"
  guard fs.stat(destination, follow_symlinks: false)?.kind == "file" else { fail "LLVM clang.cfg must be a regular file" }
  let config = scratch / "clang.cfg"
  let flags = ["--sysroot=/opt/laputa/sdk", "-fuse-ld=lld", "--rtlib=compiler-rt", "--unwindlib=none",
    "-L/opt/laputa/sdk/usr/lib", "-L/opt/laputa/llvm/lib/musl", "-static"]
  config.write(flags.join(separator: "\n") + "\n", mode: 0o644)?
  config.rename(to: destination, overwrite: true)?
  (bin / "cc").symlink(to: p"../../opt/laputa/llvm/bin/clang-23")?
  let lib = root / "usr/lib/xsh"
  lib.mkdir()?
  fs.rename_noreplace(extracted / "core/core", lib / "core")?
  add_gcc_runtime(root, scratch, host)?
  let xsh = extracted / "xsh/xsh"
  let epsh = extracted / "epsh" / f"epsh-{host.triple}-static"
  guard fs.stat(xsh, follow_symlinks: false)?.kind == "file" and fs.stat(epsh, follow_symlinks: false)?.kind == "file" else {
    fail "tool executables must be regular files"
  }
  fs.rename_noreplace(xsh, bin / "xsh")?
  fs.rename_noreplace(epsh, bin / "epsh")?
  (bin / "xsh").chmod(0o755)?
  (bin / "epsh").chmod(0o755)?
  (bin / "sh").symlink(to: p"epsh")?
  for name in ["cat", "head", "id", "mkdir", "mkfifo", "mktemp", "mv", "rm", "sleep", "su", "tee", "touch", "wc"] {
    guard fs.stat(lib / "core" / name, follow_symlinks: false)?.kind == "file" else { fail f"missing core command {name}" }
  }
  for entry in fs.children(lib / "core")? {
    let info = fs.stat(entry.path, follow_symlinks: false)?
    if info.kind == "file" and info.mode.bit_and(0o111) != 0 and !(bin / entry.name).exists(follow_symlinks: false)? {
      (bin / entry.name).symlink(to: fp"../lib/xsh/core/{entry.name}")?
    }
  }
  let notices = root / "usr/share/licenses/epsh"
  notices.mkdir()?
  for name in ["LICENSE", "THIRD-PARTY-NOTICES.txt", f"epsh-{host.triple}-static.spdx.json"] {
    fs.rename_noreplace(extracted / "epsh" / name, notices / name)?
  }
  (root / "bin").symlink(to: p"usr/bin")?
  for name in ["tmp", "dev", "proc", "etc", "workspace"] { (root / name).mkdir()? }
  # Boxes bind-mounts its generated account files over these mount points.
  for name in ["passwd", "group"] {
    let mountpoint = root / "etc" / name
    mountpoint.write("")?
    mountpoint.chmod(0o644)?
  }
  # Git and XSH read the bundle from this path when they open HTTPS connections.
  let bundle = root / "etc/ssl/certs/ca-certificates.crt"
  bundle.parent.mkdir()?
  let _ = fs.copy_file(snapshots / f"cacert-{CERTIFICATES_DATE}.pem", bundle, overwrite: false)?
  bundle.chmod(0o644)?
  Ok(inputs)
}

## Export the native compiler root to an absent directory, without downloading inputs.
export proc build(cache: Path, output: Path, boxes: Path? = null) -> Result[Manifest, Error] {
  let host = targets.native_target()?
  let inputs = sdk.native_pins()?
  let spec = sdk.Closure(sdk: cache / inputs.sdk.name, loader: cache / inputs.loader.name, llvm: cache / inputs.llvm.name)
  let destination = path.absolute(output)?
  if destination.exists(follow_symlinks: false)? { return Err(ExportError.DestinationExists(f"output already exists: {destination}")) }
  reject_extra_archives(cache, [inputs.sdk.name, inputs.loader.name, inputs.llvm.name])?
  let parent = destination.parent()
  let stage = fs.tempdir_in(parent)?
  defer { stage.close()? }
  let scratch = stage.host_path()?
  let installed = sdk.materialize(spec, scratch / "closure")?
  let root = scratch / "root"
  let laputa = root / "opt/laputa"
  laputa.mkdir()?
  (root / "lib").mkdir()?
  fs.rename_noreplace(installed.sdk, laputa / "sdk")?
  fs.rename_noreplace(installed.llvm, laputa / "llvm")?
  let loader_dir = laputa / "loader"
  loader_dir.mkdir()?
  let loader_name = f"ld-musl-{host.machine}.so.1"
  fs.rename_noreplace(installed.loader, loader_dir / loader_name)?
  (root / "lib" / loader_name).symlink(to: fp"../opt/laputa/loader/{loader_name}")?
  let tool_inputs = if let tools = boxes { add_boxes(root, scratch, tools, host)? } else { [] }
  normalize_directories(root)?
  if boxes != null { (root / "tmp").chmod(0o1777)? }
  let product = scratch / "product"
  product.mkdir()?
  product.chmod(0o755)?
  let tar = product / "root.tar"
  let entries = if boxes == null { [p"lib", p"opt"] } else { [p"bin", p"dev", p"etc", p"lib", p"opt", p"proc", p"tmp", p"usr", p"workspace"] }
  archive.create(dest: tar, root:, entries:, format: .Tar, compression: .Plain)?
  tar.chmod(0o644)?
  let oci = if boxes != null {
    let compressed = product / "root.tar.xz"
    archive.create(dest: compressed, root:, entries:, format: .Tar, compression: .Xz)?
    compressed.chmod(0o644)?
    oci_layout.write(tar, product / "oci.tar", host.machine)?
  } else { null }
  let manifest = Manifest(schema: 1, target: host.triple,
    inputs: [identity(inputs.sdk, .Sdk)?, identity(inputs.loader, .Loader)?, identity(inputs.llvm, .Llvm)?] + tool_inputs,
    archive: Archive(name: "root.tar", size: fs.stat(tar)?.size, sha256: hashing.sha256_file(tar)?), oci:)
  let manifest_file = product / "manifest.json"
  manifest_file.write(json.encode(manifest)? + "\n")?
  manifest_file.chmod(0o644)?
  fs.rename_noreplace(product, destination)?
  Ok(manifest)
}
