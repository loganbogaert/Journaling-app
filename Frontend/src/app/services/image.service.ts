import { Injectable } from '@angular/core';
import { HttpClient } from '@angular/common/http';
import { Observable } from 'rxjs';
import { API_BASE_URL } from '../utils/constants';

export interface ImageEntry {
  objectName: string;
  viewUrl: string;
}

@Injectable({ providedIn: 'root' })
export class ImageService {
  constructor(private http: HttpClient) {}

  getViewUrls(tradeId: number): Observable<{ urls: ImageEntry[] }> {
    return this.http.get<{ urls: ImageEntry[] }>(
      `${API_BASE_URL}/trades/${tradeId}/pictures/presigned-urls`,
    );
  }

  uploadFile(tradeId: number, file: File): Observable<{ objectName: string }> {
    return this.http.post<{ objectName: string }>(
      `${API_BASE_URL}/trades/${tradeId}/pictures/upload`,
      file,
      { headers: { 'Content-Type': file.type || 'application/octet-stream' } },
    );
  }

  deleteImage(tradeId: number, objectName: string): Observable<void> {
    return this.http.delete<void>(`${API_BASE_URL}/trades/${tradeId}/pictures`, {
      body: { objectName },
    });
  }
}
