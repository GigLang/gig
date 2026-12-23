%global debug_package %{nil}
%global __os_install_post %{nil}
%define _build_id_links none

Name:           gig
Version:        %{?_gig_version}%{!?_gig_version:0.2.0}
Release:        1%{?dist}
Summary:        Memory-safe runtime-less systems programming language with coroutines
License:        MIT
URL:            https://gig-lang.org
AutoReqProv:    no
Recommends:     gcc

%description
Gig is a native, memory-safe systems programming language combining Zig's
explicit comptime-driven design and zero runtime/GC overhead with compile-time
verified affine/linear ownership (unique, move, with), deep immutability
(freeze / frozen), lexical regions, checked local var bindings, structured
stackful coroutines (scope / spawn / join), and guaranteed tail calls.

%prep

%build
if [ -z "%{_bundle_dir}" ] || [ ! -d "%{_bundle_dir}" ]; then
  echo "error: define _bundle_dir pointing to prebuilt Gig release directory" >&2
  exit 1
fi

%install
rm -rf %{buildroot}
mkdir -p %{buildroot}%{_bindir}
mkdir -p %{buildroot}%{_prefix}/lib/gig
mkdir -p %{buildroot}%{_datadir}/licenses/%{name}
mkdir -p %{buildroot}%{_docdir}/%{name}
mkdir -p %{buildroot}%{_mandir}/man1

install -m 0755 "%{_bundle_dir}/gig" %{buildroot}%{_bindir}/gig
if [ -f "%{_bundle_dir}/gigc" ]; then
  install -m 0755 "%{_bundle_dir}/gigc" %{buildroot}%{_bindir}/gigc
fi

cp -a "%{_bundle_dir}/lib/." %{buildroot}%{_prefix}/lib/gig/
find %{buildroot}%{_prefix}/lib/gig -type d -exec chmod 0755 {} +
find %{buildroot}%{_prefix}/lib/gig -type f -exec chmod 0644 {} +

install -m 0644 "%{_repo_root}/LICENSE" %{buildroot}%{_datadir}/licenses/%{name}/LICENSE
install -m 0644 "%{_repo_root}/README.md" %{buildroot}%{_docdir}/%{name}/README.md
gzip -n -9 -c "%{_repo_root}/packaging/common/gig.1" > %{buildroot}%{_mandir}/man1/gig.1.gz
chmod 0644 %{buildroot}%{_mandir}/man1/gig.1.gz

%files
%license %{_datadir}/licenses/%{name}/LICENSE
%doc %{_docdir}/%{name}/README.md
%{_bindir}/gig
%ifarch x86_64
%{_bindir}/gigc
%endif
%{_prefix}/lib/gig
%{_mandir}/man1/gig.1*

%changelog
* Tue Dec 22 2026 Dr Maxim Orlovsky <orlovsky@ubideco.org> - 0.2.0-1
- Gig 0.2.0 release with checked local var bindings and self-hosted gigc compiler
