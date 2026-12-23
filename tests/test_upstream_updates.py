"""Test discovery identity, GrapheneOS patch adaptation, and artifact consistency."""
import importlib.util
import json
import io
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS=Path(__file__).resolve().parents[1]/'scripts'


def load(name):
    spec=importlib.util.spec_from_file_location(name,SCRIPTS/(name+'.py'))
    module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
    return module


track=load('track-upstreams')
refresh=load('refresh-kernel-snapshot')
validate=load('validate-prepared-update')


class DiscoveryTests(unittest.TestCase):
    def test_annotated_release_tag_uses_commit_not_tag_object(self):
        tag='refs/tags/2026111800'
        text='a'*40+'\t'+tag+'\n'+'b'*40+'\t'+tag+'^{}\n'
        with patch.object(track.subprocess,'check_output',return_value=text):
            self.assertEqual(track.remote_commit('https://example.test/repo',tag),'b'*40)

    def run_discovery(self, ksu_changed=False):
        baseline=track.baseline()
        with tempfile.TemporaryDirectory() as d:
            out=Path(d)/'candidate.json'; outputs=Path(d)/'outputs'
            commits=[baseline['wrapper_commit'], 'f'*40 if ksu_changed else baseline['kernelsu_next_commit'], baseline['susfs_base_commit']]
            previous = dict(baseline, custota_zip_sha256=json.loads((track.ROOT/'ota/tangorpro.json').read_text())['custota_zip_sha256'])
            previous_file = Path(d)/'previous.json'
            previous_file.write_text(json.dumps(previous))
            with patch('sys.argv',['track-upstreams.py','--output',str(out),'--previous',str(previous_file)]), \
                 patch.dict(os.environ,{'GITHUB_OUTPUT':str(outputs)}), \
                 patch.object(track.urllib.request,'urlopen',return_value=io.BytesIO(b'2026111800 1794968526 tangorpro stable')), \
                 patch.object(track,'remote_commit',side_effect=commits), \
                 patch('builtins.print'):
                track.main()
            return outputs.read_text(),json.loads(out.read_text())

    def test_unchanged_upstreams_skip_scheduled_build(self):
        output,state=self.run_discovery()
        self.assertIn('build=false',output)

    def test_kernelsu_update_triggers_build_without_os_update(self):
        output,state=self.run_discovery(ksu_changed=True)
        self.assertIn('build=true',output)
        self.assertEqual(state['release'],'2026111800')
        self.assertEqual(state['kernelsu_next_commit'],'f'*40)

    def test_missing_ref_fails(self):
        with patch.object(track.subprocess,'check_output',return_value=''):
            with self.assertRaises(ValueError): track.remote_commit('url','refs/heads/dev-susfs')

    def test_each_upstream_independently_triggers_new_fingerprint(self):
        state={'release':'2026111800','wrapper_commit':'a'*40,'kernelsu_next_commit':'b'*40,'susfs_base_commit':'c'*40}
        for key in state:
            changed=dict(state);changed[key]='2026112800' if key=='release' else 'd'*40
            self.assertNotEqual(track.fingerprint(state),track.fingerprint(changed))


class PatchTests(unittest.TestCase):
    def test_known_graphene_includes_preserved(self):
        patch_text='''@@ -64,6 +64,9 @@
 #include <linux/io_uring.h>
 #include <linux/syscall_user_dispatch.h>
 #include <linux/coredump.h>
+#ifdef CONFIG_KSU_SUSFS
+#include <linux/susfs_def.h>
+#endif
@@ -43,6 +43,21 @@
 #include "conditional.h"
 #include "ima.h"
\x20
+functional change retained
'''
        with tempfile.TemporaryDirectory() as d:
            root=Path(d);(root/'fs').mkdir();(root/'security/selinux').mkdir(parents=True)
            (root/'fs/exec.c').write_text('#include <linux/random.h>\n')
            (root/'security/selinux/selinuxfs.c').write_text('#include "ss/services.h"\n#include "ss/symtab.h"\n')
            result=refresh.adapt_patch(patch_text,root)
            self.assertIn(' #include <linux/random.h>\n+#ifdef',result)
            self.assertIn(' #include "ss/services.h"\n #include "ss/symtab.h"',result)
            self.assertIn('+functional change retained',result)

    def test_grapheneos_context_only_changes_followed_without_touching_susfs_lines(self):
        patch_text=(' \t\t\t\t  STATX_ATTR_DAX);\n \n \tmnt_userns = mnt_user_ns(path->mnt);\n'
                    '+#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT\n+susfs stat logic\n'
                    ' \tmnt->mnt.mnt_flags &= ~(MNT_WRITE_HOLD|MNT_MARKED|MNT_INTERNAL);\n \n'
                    '+#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n+\tif (unlikely(is_mnt_ksu_unshared))\n'
                    '@@ -232,7 +304,16 @@ static int vfs_statx(int dfd, struct filename *filename, int flags,\n'
                    ' \n \terror = vfs_getattr(&path, stat, request_mask, flags);\n \n'
                    '+#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT\n+susfs statx logic\n')
        with tempfile.TemporaryDirectory() as d:
            root=Path(d);(root/'fs').mkdir();(root/'security/selinux').mkdir(parents=True)
            (root/'fs/exec.c').write_text('')
            (root/'security/selinux/selinuxfs.c').write_text('')
            (root/'fs/stat.c').write_text('\t\t\t\t  STATX_ATTR_DAX |\n\t\t\t\t  STATX_ATTR_VERITY);\n'
                                          '\terror = vfs_getattr(&path, stat, request_mask, flags);\n'
                                          '\tif (error)\n\t\tgoto out_path;\n')
            (root/'fs/namespace.c').write_text('&= ~(MNT_WRITE_HOLD|MNT_MARKED|MNT_INTERNAL|MNT_UMOUNT);\n')
            result=refresh.adapt_patch(patch_text,root)
            self.assertIn(' \t\t\t\t  STATX_ATTR_VERITY);\n',result)
            self.assertIn('MNT_INTERNAL|MNT_UMOUNT);\n',result)
            self.assertIn('+susfs stat logic\n',result)
            self.assertIn('+\tif (unlikely(is_mnt_ksu_unshared))\n',result)
            # vfs_statx error-check context is followed; SUS_KSTAT addition stays.
            self.assertIn('@@ -232,9 +304,18 @@',result)
            self.assertIn(' \terror = vfs_getattr(&path, stat, request_mask, flags);\n \tif (error)\n \t\tgoto out_path;\n \n',result)
            self.assertIn('+susfs statx logic\n',result)
            # An unchanged kernel leaves the patch alone: nothing is rewritten speculatively.
            (root/'fs/stat.c').write_text('\t\t\t\t  STATX_ATTR_DAX);\n')
            (root/'fs/namespace.c').write_text('&= ~(MNT_WRITE_HOLD|MNT_MARKED|MNT_INTERNAL);\n')
            self.assertEqual(refresh.adapt_patch(patch_text,root),patch_text.lstrip('\n'))

    def test_unknown_kbuild_layout_stops(self):
        with self.assertRaises(ValueError): refresh.pin_kbuild('new upstream layout',33647,'v3.4.2','a'*40)

    def test_manager_version_pinned_without_network_commands(self):
        text='# Check if this is a git repository\nfetch old branch\nKSU_NEW_DCACHE_FLUSH := value\n'
        result=refresh.pin_kbuild(text,33647,'v3.4.2','a'*40)
        self.assertIn('KSU_VERSION := 33647',result)
        self.assertIn('KSU_VERSION_TAG := v3.4.2',result)
        self.assertNotIn('fetch old branch',result)
        self.assertIn(r'-DKSU_VERSION_TAG=\"$(KSU_VERSION_TAG)\"',result)


class PreparedRecords(unittest.TestCase):
    def test_mixed_kernel_commits_rejected(self):
        state={'release':'2026111800','wrapper_commit':'a'*40,'kernelsu_next_commit':'b'*40,'susfs_base_commit':'c'*40,'fingerprint':'f'}
        provenance={**state,'grapheneos_release':'2026111800','kernelsu_next_commit':'d'*40,'upstream_fingerprint':'f'}
        with tempfile.TemporaryDirectory() as d:
            root=Path(d)
            for name,data in [('candidate.json',state),('source-provenance.json',provenance),('ota-config.json',{'release':'2026111800'})]:
                (root/name).write_text(json.dumps(data))
            with self.assertRaisesRegex(ValueError,'Mismatched source commit'):
                validate.validate(root)


class ApplyTolerantTests(unittest.TestCase):
    def _repo(self, d, path, content):
        root=Path(d)
        subprocess.run(['git','init','-q',str(root)],check=True)
        (root/path).parent.mkdir(parents=True,exist_ok=True)
        (root/path).write_text(content)
        subprocess.run(['git','-C',str(root),'add','-A'],check=True)
        subprocess.run(['git','-C',str(root),'-c','user.email=t@t','-c','user.name=t','commit','-qm','x'],check=True)
        return root

    def test_context_drift_is_followed_and_repinned(self):
        with tempfile.TemporaryDirectory() as d, tempfile.TemporaryDirectory() as t:
            # Upstream drifted its top two lines; the patch still carries the old ones.
            root=self._repo(d,'foo.c','line1\nline2\nanchor_before\nkeep_me\nanchor_after\nline6\n')
            patch_text=('diff --git a/foo.c b/foo.c\n--- a/foo.c\n+++ b/foo.c\n'
                        '@@ -1,6 +1,7 @@\n old1\n old2\n anchor_before\n keep_me\n'
                        '+inserted\n anchor_after\n line6\n')
            strict=subprocess.run(['git','-C',str(root),'apply','-'],input=patch_text,
                                  text=True,capture_output=True)
            self.assertNotEqual(strict.returncode,0)  # strict apply fails on the drift
            clean=refresh.apply_pinned(root,patch_text,Path(t))
            self.assertIn('+inserted',clean)           # functional addition preserved
            self.assertEqual(subprocess.run(['git','-C',str(root),'status','--porcelain'],
                             capture_output=True,text=True).stdout,'')  # tree restored
            recheck=subprocess.run(['git','-C',str(root),'apply','--check','-'],input=clean,
                                   text=True,capture_output=True)
            self.assertEqual(recheck.returncode,0)      # repinned diff is strict-clean

    def test_unplaceable_functional_hunk_fails_closed(self):
        with tempfile.TemporaryDirectory() as d, tempfile.TemporaryDirectory() as t:
            root=self._repo(d,'foo.c','alpha\nbeta\ngamma\n')
            patch_text=('diff --git a/foo.c b/foo.c\n--- a/foo.c\n+++ b/foo.c\n'
                        '@@ -1,3 +1,3 @@\n totally\n-absent_removed\n+replacement\n missing\n')
            with self.assertRaises(ValueError):
                refresh.apply_pinned(root,patch_text,Path(t))

    def test_verify_flags_dropped_addition(self):
        with tempfile.TemporaryDirectory() as d:
            root=self._repo(d,'foo.c','x\n')  # clean tree: nothing was added
            with self.assertRaises(ValueError):
                refresh.verify_functional_lines(root,'@@ -0,0 +1 @@\n+ghost\n')


if __name__=='__main__': unittest.main()
