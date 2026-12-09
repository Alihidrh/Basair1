// Collection adapter only. Uses the application's already packaged SQLite.
// No retrieval, language evaluation, model loader, or index implementation.
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.IO;

public static class BasairSnapshot {
    [DllImport("kernel32", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern IntPtr LoadLibrary(string path);
    [DllImport("sqlite3", CallingConvention=CallingConvention.Cdecl)]
    static extern int sqlite3_open_v2(byte[] path, out IntPtr db, int flags, IntPtr vfs);
    [DllImport("sqlite3", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_close(IntPtr db);
    [DllImport("sqlite3", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_busy_timeout(IntPtr db, int ms);
    [DllImport("sqlite3", CallingConvention=CallingConvention.Cdecl)] static extern IntPtr sqlite3_backup_init(IntPtr dst, byte[] dn, IntPtr src, byte[] sn);
    [DllImport("sqlite3", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_backup_step(IntPtr backup, int pages);
    [DllImport("sqlite3", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_backup_finish(IntPtr backup);
    [DllImport("sqlite3", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int n, out IntPtr stmt, IntPtr tail);
    [DllImport("sqlite3", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_step(IntPtr stmt);
    [DllImport("sqlite3", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_finalize(IntPtr stmt);
    [DllImport("sqlite3", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_stmt_readonly(IntPtr stmt);
    [DllImport("sqlite3", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_column_count(IntPtr stmt);
    [DllImport("sqlite3", CallingConvention=CallingConvention.Cdecl)] static extern IntPtr sqlite3_column_name(IntPtr stmt, int i);
    [DllImport("sqlite3", CallingConvention=CallingConvention.Cdecl)] static extern IntPtr sqlite3_column_text(IntPtr stmt, int i);
    [DllImport("sqlite3", CallingConvention=CallingConvention.Cdecl)] static extern int sqlite3_column_type(IntPtr stmt, int i);
    static byte[] Utf8(string s) { return Encoding.UTF8.GetBytes(s + "\0"); }
    static string Text(IntPtr p) {
        if (p == IntPtr.Zero) return null;
        int n=0; while(Marshal.ReadByte(p,n)!=0) n++;
        byte[] b=new byte[n]; Marshal.Copy(p,b,0,n); return Encoding.UTF8.GetString(b);
    }
    public static void Load(string path) {
        if(LoadLibrary(Path.GetFullPath(path))==IntPtr.Zero) throw new IOException("Cannot load packaged SQLite: " + Marshal.GetLastWin32Error());
    }
    static IntPtr Open(string path, int flags) {
        IntPtr db; int rc=sqlite3_open_v2(Utf8(Path.GetFullPath(path)),out db,flags,IntPtr.Zero);
        if(rc!=0) { if(db!=IntPtr.Zero) sqlite3_close(db); throw new IOException("SQLite open failed: " + rc); }
        sqlite3_busy_timeout(db,5000); return db;
    }
    public static void Copy(string source, string destination) {
        if(File.Exists(destination)) throw new IOException("Snapshot already exists; never overwritten");
        if(Path.GetFullPath(source).Equals(Path.GetFullPath(destination),StringComparison.OrdinalIgnoreCase)) throw new IOException("Source equals destination");
        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(destination)));
        IntPtr src=Open(source,1), dst=IntPtr.Zero, backup=IntPtr.Zero;
        bool complete=false;
        try {
            dst=Open(destination,6); backup=sqlite3_backup_init(dst,Utf8("main"),src,Utf8("main"));
            if(backup==IntPtr.Zero) throw new IOException("SQLite backup init failed");
            // A busy/changing source is refused; no retry loop or raw WAL copy.
            int rc=sqlite3_backup_step(backup,-1);
            int end=sqlite3_backup_finish(backup); backup=IntPtr.Zero;
            if(rc!=101 || end!=0) throw new IOException("SQLite backup incomplete: " + rc + "/" + end);
            complete=true;
        } finally {
            if(backup!=IntPtr.Zero) sqlite3_backup_finish(backup);
            if(dst!=IntPtr.Zero) sqlite3_close(dst); sqlite3_close(src);
            if(!complete && File.Exists(destination)) File.Delete(destination);
        }
        var rows=Query(destination,"PRAGMA integrity_check");
        if(rows.Count!=1 || rows[0]["integrity_check"]!="ok") {
            File.Delete(destination); throw new IOException("Snapshot integrity check failed");
        }
    }
    public static List<Dictionary<string,string>> Query(string path,string sql) {
        IntPtr db=Open(path,1), stmt=IntPtr.Zero;
        try {
            if(sqlite3_prepare_v2(db,Utf8(sql),-1,out stmt,IntPtr.Zero)!=0 || stmt==IntPtr.Zero) throw new IOException("SQLite query prepare failed");
            if(sqlite3_stmt_readonly(stmt)==0) throw new IOException("Only read-only collection queries allowed");
            var rows=new List<Dictionary<string,string>>(); int rc;
            while((rc=sqlite3_step(stmt))==100) {
                var row=new Dictionary<string,string>();
                for(int i=0;i<sqlite3_column_count(stmt);i++) row[Text(sqlite3_column_name(stmt,i))]=sqlite3_column_type(stmt,i)==5?null:Text(sqlite3_column_text(stmt,i));
                rows.Add(row);
            }
            if(rc!=101) throw new IOException("SQLite query failed: " + rc);
            return rows;
        } finally { if(stmt!=IntPtr.Zero) sqlite3_finalize(stmt); sqlite3_close(db); }
    }
}
