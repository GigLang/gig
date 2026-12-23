class Gig < Formula
  desc "Memory-safe runtime-less systems programming language with coroutines"
  homepage "https://gig-lang.org"
  version "0.2.0"
  license "MIT"

  on_macos do
    on_arm do
      url "https://github.com/GigLang/gig/releases/download/v0.2.0/gig-aarch64-macos-0.2.0.tar.xz"
      sha256 "cc6bb517b1e00b30626a60eeceb7120d45b9fe2b7a089e70c089057abb124ecd"
    end
    on_intel do
      url "https://github.com/GigLang/gig/releases/download/v0.2.0/gig-x86_64-macos-0.2.0.tar.xz"
      sha256 "8a5ce0c40110c78ad08b669419abee32fef514a3a6736dc0e6eb50255f029fe8"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/GigLang/gig/releases/download/v0.2.0/gig-aarch64-linux-0.2.0.tar.xz"
      sha256 "f8cf7bebcdc91a84d1d2657c7c681738e8a9d388aad526439bba42f407cbf91c"
    end
    on_intel do
      url "https://github.com/GigLang/gig/releases/download/v0.2.0/gig-x86_64-linux-0.2.0.tar.xz"
      sha256 "a987397c7723d5a26da04297fdab8c9c3f38431577af654cbc5e00e993ec9a2f"
    end
  end

  def install
    bin.install "gig"
    bin.install "gigc" if File.exist?("gigc")
    (lib/"gig").install Dir["lib/*"]
    doc.install "README.md"
  end

  test do
    assert_equal version.to_s, shell_output("#{bin}/gig version").strip
    (testpath/"hello.gig").write <<~GIG
      const std = @import("std");
      pub fn main() void {
          const xs = [3]u32{ 10, 20, 12 };
          const sum = for (acc = @as(u32, 0); xs) |x| acc + x;
          std.debug.assert(sum == 42);
      }
    GIG
    system bin/"gig", "build-exe", "-Werror", testpath/"hello.gig"
    system testpath/"hello"
  end
end
