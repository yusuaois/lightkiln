/* The interfaces and constants of WPD that are used here, from PortableDevice.h,
 * PortableDeviceApi.h and WpdMtpExtensions.h of the Windows SDK. MinGW does not have them. */
#ifndef LIGHTKILN_WPD_H
#define LIGHTKILN_WPD_H

#include <windows.h>
#include <portabledevicetypes.h>

/* ---- Interfaces ---- */

struct IPortableDeviceEventCallback : IUnknown {
	virtual HRESULT STDMETHODCALLTYPE OnEvent (IPortableDeviceValues *parameters) = 0;
};
struct IPortableDevice : IUnknown {
	virtual HRESULT STDMETHODCALLTYPE Open (LPCWSTR id, IPortableDeviceValues *client) = 0;
	virtual HRESULT STDMETHODCALLTYPE SendCommand (DWORD flags, IPortableDeviceValues *in, IPortableDeviceValues **out) = 0;
	virtual HRESULT STDMETHODCALLTYPE Content (IUnknown **content) = 0;
	virtual HRESULT STDMETHODCALLTYPE Capabilities (IUnknown **capabilities) = 0;
	virtual HRESULT STDMETHODCALLTYPE Cancel () = 0;
	virtual HRESULT STDMETHODCALLTYPE Close () = 0;
	virtual HRESULT STDMETHODCALLTYPE Advise (DWORD flags, IPortableDeviceEventCallback *callback, IPortableDeviceValues *parameters, LPWSTR *cookie) = 0;
	virtual HRESULT STDMETHODCALLTYPE Unadvise (LPCWSTR cookie) = 0;
	virtual HRESULT STDMETHODCALLTYPE GetPnPDeviceID (LPWSTR *id) = 0;
};
struct IPortableDeviceManager : IUnknown {
	virtual HRESULT STDMETHODCALLTYPE GetDevices (LPWSTR *ids, DWORD *count) = 0;
	virtual HRESULT STDMETHODCALLTYPE RefreshDeviceList () = 0;
	virtual HRESULT STDMETHODCALLTYPE GetDeviceFriendlyName (LPCWSTR id, WCHAR *name, DWORD *size) = 0;
	virtual HRESULT STDMETHODCALLTYPE GetDeviceDescription (LPCWSTR id, WCHAR *name, DWORD *size) = 0;
	virtual HRESULT STDMETHODCALLTYPE GetDeviceManufacturer (LPCWSTR id, WCHAR *name, DWORD *size) = 0;
	virtual HRESULT STDMETHODCALLTYPE GetDeviceProperty (LPCWSTR id, LPCWSTR property, BYTE *data, DWORD *size, DWORD *type) = 0;
	virtual HRESULT STDMETHODCALLTYPE GetPrivateDevices (LPWSTR *ids, DWORD *count) = 0;
};

inline const GUID iid_device = { 0x625e2df8, 0x6392, 0x4cf0, { 0x9a, 0xd1, 0x3c, 0xfa, 0x5f, 0x17, 0x77, 0x5c } };
inline const GUID iid_callback = { 0xa8792a31, 0xf385, 0x493c, { 0xa8, 0x93, 0x40, 0xf6, 0x4e, 0xb4, 0x5f, 0x6e } };
inline const GUID iid_manager = { 0xa1567595, 0x4c2f, 0x4574, { 0xa6, 0xfa, 0xec, 0xef, 0x91, 0x7b, 0x9a, 0x40 } };
inline const GUID iid_params = { 0x89b2e422, 0x4f1b, 0x4316, { 0xbc, 0xef, 0xa4, 0x4a, 0xfe, 0xa8, 0x3e, 0xb3 } };
inline const GUID iid_values = { 0x6848f6f2, 0x3155, 0x4f86, { 0xb6, 0xf5, 0x26, 0x3e, 0xee, 0xab, 0x31, 0x43 } };

inline const GUID clsid_device = { 0xf7c0039a, 0x4762, 0x488a, { 0xb4, 0xb3, 0x76, 0x0e, 0xf9, 0xa1, 0xba, 0x9b } }; /* PortableDeviceFTM */
inline const GUID clsid_manager = { 0x0af10cec, 0x2ecd, 0x4b92, { 0x95, 0x81, 0x34, 0xf6, 0xae, 0x06, 0x37, 0xf3 } };
inline const GUID clsid_params = { 0x08a99e2f, 0x6d6d, 0x4b80, { 0xaf, 0x5a, 0xba, 0xf2, 0xbc, 0xbe, 0x4c, 0xb9 } };
inline const GUID clsid_values = { 0x0c15d503, 0xd017, 0x47ce, { 0x90, 0x16, 0x7b, 0x3f, 0x97, 0x87, 0x21, 0xcc } };

/* ---- Properties and commands ---- */

inline const PROPERTYKEY command_category = { { 0xf0422a9c, 0x5dc8, 0x4440, { 0xb5, 0xbd, 0x5d, 0xf2, 0x88, 0x35, 0x65, 0x8a } }, 1001 };
inline const PROPERTYKEY command_id = { command_category.fmtid, 1002 };
inline const PROPERTYKEY command_result = { command_category.fmtid, 1003 };

inline const GUID mtp = { 0x4d545058, 0x1a2e, 0x4106, { 0xa3, 0x57, 0x77, 0x1e, 0x08, 0x19, 0xfc, 0x56 } };
enum : DWORD { MTP_NO_DATA = 12, MTP_DATA_TO_READ = 13, MTP_DATA_TO_WRITE = 14, MTP_READ_DATA = 15, MTP_WRITE_DATA = 16, MTP_END_TRANSFER = 17 };
inline const PROPERTYKEY operation_code = { mtp, 1001 };
inline const PROPERTYKEY operation_params = { mtp, 1002 };
inline const PROPERTYKEY response_code = { mtp, 1003 };
inline const PROPERTYKEY response_params = { mtp, 1004 };
inline const PROPERTYKEY transfer_context = { mtp, 1006 };
inline const PROPERTYKEY transfer_total = { mtp, 1007 };
inline const PROPERTYKEY transfer_to_read = { mtp, 1008 };
inline const PROPERTYKEY transfer_to_write = { mtp, 1010 };
inline const PROPERTYKEY transfer_data = { mtp, 1012 };
inline const PROPERTYKEY transfer_best_size = { mtp, 1013 };

inline const GUID client = { 0x204d9f0c, 0x2292, 0x4080, { 0x9f, 0x42, 0x40, 0x66, 0x4e, 0x70, 0xf8, 0x59 } };
inline const PROPERTYKEY client_name = { client, 2 }, client_major = { client, 3 }, client_minor = { client, 4 },
	client_revision = { client, 5 }, client_security = { client, 8 };

inline const PROPERTYKEY event_id = { { 0x15ab1953, 0xf817, 0x4fef, { 0xa9, 0x21, 0x56, 0x76, 0xe8, 0x38, 0xf6, 0xe0 } }, 3 };
inline const PROPERTYKEY event_params = { { 0x4d545058, 0xef88, 0x4e4d, { 0x95, 0xc3, 0x4f, 0x32, 0x7f, 0x72, 0x8a, 0x96 } }, 1011 };
inline const PROPERTYKEY object_id = { { 0xef6b490d, 0x5cd8, 0x437a, { 0xaf, 0xfc, 0xda, 0x8b, 0x60, 0xee, 0x4a, 0x3c } }, 2 };
inline const GUID event_vendor = { 0, 0x5738, 0x4ff2, { 0x84, 0x45, 0xbe, 0x31, 0x26, 0x69, 0x10, 0x59 } };
inline const GUID event_object_added = { 0xa726da95, 0xe207, 0x4b02, { 0x8d, 0x44, 0xbe, 0xf2, 0xe8, 0x6c, 0xbf, 0xfc } };
inline const GUID event_device_removed = { 0xe4cbca1b, 0x6918, 0x48b9, { 0x85, 0xee, 0x02, 0xbe, 0x7c, 0x85, 0x0a, 0xf9 } };

#endif
