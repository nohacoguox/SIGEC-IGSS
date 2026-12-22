import React, { useEffect, useState } from 'react';
import {
  Alert,
  Button,
  CircularProgress,
  Dialog,
  DialogActions,
  DialogContent,
  DialogTitle,
  TextField,
  Typography,
} from '@mui/material';
import api from '../../../../api';

export type NuevoCodigoCatalogo = {
  codigo: string;
  descripcion: string;
  origen: string;
  manual?: boolean;
};

type SiafNuevoCodigoDialogProps = {
  /** Código que no se encontró; null cierra el diálogo. */
  codigo: string | null;
  origen: string;
  onClose: () => void;
  /** Se llama con el código guardado (o el que ya existía) para llenar la fila. */
  onAgregado: (resultado: NuevoCodigoCatalogo) => void;
};

const MAX_DESCRIPCION = 500;

const SiafNuevoCodigoDialog: React.FC<SiafNuevoCodigoDialogProps> = ({
  codigo,
  origen,
  onClose,
  onAgregado,
}) => {
  const [descripcion, setDescripcion] = useState('');
  const [guardando, setGuardando] = useState(false);
  const [error, setError] = useState('');

  useEffect(() => {
    if (codigo != null) {
      setDescripcion('');
      setError('');
      setGuardando(false);
    }
  }, [codigo]);

  const guardar = async () => {
    const texto = descripcion.replace(/\s+/g, ' ').trim();
    if (!texto) {
      setError('Escriba la descripción del código.');
      return;
    }
    setGuardando(true);
    setError('');
    try {
      const res = await api.post('/catalogo-productos/codigo', { origen, codigo, descripcion: texto });
      onAgregado(res.data);
    } catch (err: any) {
      // Otro usuario lo agregó mientras tanto: usar el que ya existe.
      if (err.response?.status === 409 && err.response.data?.descripcion) {
        onAgregado(err.response.data);
        return;
      }
      setError(err.response?.data?.message || 'No se pudo agregar el código al catálogo.');
      setGuardando(false);
    }
  };

  return (
    <Dialog open={codigo != null} onClose={guardando ? undefined : onClose} maxWidth="sm" fullWidth>
      <DialogTitle>Agregar código al catálogo {origen}</DialogTitle>
      <DialogContent>
        <Typography variant="body2" sx={{ mb: 2 }}>
          El código <strong>{codigo}</strong> no existe en el catálogo {origen}. Escriba su descripción para
          agregarlo; después aparecerá con esa descripción cada vez que se use.
        </Typography>
        <TextField
          label="Código"
          value={codigo ?? ''}
          fullWidth
          disabled
          sx={{ mb: 2 }}
        />
        <TextField
          label="Descripción"
          value={descripcion}
          onChange={(e) => setDescripcion(e.target.value.slice(0, MAX_DESCRIPCION))}
          fullWidth
          multiline
          minRows={3}
          autoFocus
          required
          disabled={guardando}
          helperText={`${descripcion.length}/${MAX_DESCRIPCION}`}
        />
        {error && (
          <Alert severity="error" sx={{ mt: 2 }}>
            {error}
          </Alert>
        )}
      </DialogContent>
      <DialogActions>
        <Button onClick={onClose} disabled={guardando}>
          Cancelar
        </Button>
        <Button
          variant="contained"
          onClick={guardar}
          disabled={guardando || !descripcion.trim()}
          startIcon={guardando ? <CircularProgress size={16} color="inherit" /> : undefined}
        >
          Agregar al catálogo
        </Button>
      </DialogActions>
    </Dialog>
  );
};

export default SiafNuevoCodigoDialog;
