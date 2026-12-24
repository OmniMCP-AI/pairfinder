param(
    [Parameter(Mandatory)][string] $Source,
    [Parameter(Mandatory)][string] $Shortcut
)

$ErrorActionPreference = 'Stop'

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

namespace PairFinder
{
    public static class ShellDropFixture
    {
        private static readonly Guid DataObjectHandler = new Guid("B8C0BD9F-ED24-455C-83E6-D5390C4FE8C4");
        private static readonly Guid ShellUIObjectHandler = new Guid("3981E225-F559-11D3-8E3A-00C04F6837D5");
        private const uint CopyEffect = 1;
        private const uint LinkEffect = 4;
        private const uint LeftButton = 1;

        [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IShellItem
        {
            void BindToHandler(IntPtr bindContext, in Guid handler, in Guid riid,
                [MarshalAs(UnmanagedType.Interface)] out object value);
        }

        [ComImport, Guid("00000122-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IDropTarget
        {
            void DragEnter(IDataObject data, uint keys, PointL cursor, ref uint effect);
            void DragOver(uint keys, PointL cursor, ref uint effect);
            void DragLeave();
            void Drop(IDataObject data, uint keys, PointL cursor, ref uint effect);
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct PointL
        {
            public int X;
            public int Y;
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, PreserveSig = false)]
        private static extern void SHCreateItemFromParsingName(string path, IntPtr bindContext, in Guid riid,
            [MarshalAs(UnmanagedType.Interface)] out IShellItem item);

        [DllImport("ole32.dll", ExactSpelling = true)]
        private static extern int OleInitialize(IntPtr reserved);

        [DllImport("ole32.dll", ExactSpelling = true)]
        private static extern void OleUninitialize();

        public static void DropFile(string source, string shortcut)
        {
            Marshal.ThrowExceptionForHR(OleInitialize(IntPtr.Zero));
            IShellItem sourceItem = null;
            IShellItem shortcutItem = null;
            object data = null;
            object target = null;
            try
            {
                Guid shellItem = typeof(IShellItem).GUID;
                SHCreateItemFromParsingName(source, IntPtr.Zero, shellItem, out sourceItem);
                SHCreateItemFromParsingName(shortcut, IntPtr.Zero, shellItem, out shortcutItem);
                sourceItem.BindToHandler(IntPtr.Zero, DataObjectHandler, typeof(IDataObject).GUID, out data);
                shortcutItem.BindToHandler(IntPtr.Zero, ShellUIObjectHandler, typeof(IDropTarget).GUID, out target);

                // Explorer Send To passes the file's Shell data object to the shortcut's drop target.
                IDropTarget dropTarget = (IDropTarget)target;
                IDataObject fileData = (IDataObject)data;
                PointL cursor = new PointL { X = 0, Y = 0 };
                uint effect = CopyEffect | LinkEffect;
                dropTarget.DragEnter(fileData, LeftButton, cursor, ref effect);
                effect &= CopyEffect | LinkEffect;
                if (effect == 0)
                {
                    dropTarget.DragLeave();
                    throw new InvalidOperationException("The Send To shortcut refused the Shell file drop.");
                }
                dropTarget.Drop(fileData, LeftButton, cursor, ref effect);
            }
            finally
            {
                if (target != null) Marshal.ReleaseComObject(target);
                if (data != null) Marshal.ReleaseComObject(data);
                if (shortcutItem != null) Marshal.ReleaseComObject(shortcutItem);
                if (sourceItem != null) Marshal.ReleaseComObject(sourceItem);
                OleUninitialize();
            }
        }
    }
}
'@

[PairFinder.ShellDropFixture]::DropFile($Source, $Shortcut)
